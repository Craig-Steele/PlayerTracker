import Foundation
import Fluent
import Vapor

private struct UserStoreKey: StorageKey {
    typealias Value = UserStore
}

// Concurrency-safe store for character and turn state.
actor UserStore {
    @dynamicMemberLookup
    private struct StoredCharacter {
        var character: CharacterState
        var revision: UInt64
        var broadcastRevision: UInt64
        var persistedRevision: UInt64
        var lastChangedAt: ContinuousClock.Instant
        var persistenceInFlightRevision: UInt64?
        var campaignID: UUID?

        subscript<Value>(dynamicMember keyPath: KeyPath<CharacterState, Value>) -> Value {
            character[keyPath: keyPath]
        }

        subscript<Value>(dynamicMember keyPath: WritableKeyPath<CharacterState, Value>) -> Value {
            get { character[keyPath: keyPath] }
            set { character[keyPath: keyPath] = newValue }
        }

        init(
            character: CharacterState,
            campaignID: UUID?,
            now: ContinuousClock.Instant,
            isLoaded: Bool
        ) {
            self.character = character
            self.campaignID = campaignID
            revision = isLoaded ? 0 : 1
            broadcastRevision = 0
            persistedRevision = isLoaded ? 0 : 0
            lastChangedAt = now
            persistenceInFlightRevision = nil
        }
    }

    private var storage: [UUID: StoredCharacter] = [:]
    private let syncClock = ContinuousClock()
    private var pendingBroadcastEvents: [String: (event: String, sequence: UInt64)] = [:]
    private var nextBroadcastEventSequence: UInt64 = 0
    private var campaignTurns: [String: TurnState] = [:]
    private var database: (any Database)?
    private var currentCampaignID: UUID?
    private var currentCampaignName: String?
    private var currentRulesetId: String?
    private var currentEncounterState: EncounterState = .new
    private var currentRefereeSessionIDs: Set<UUID> = []
    private let immediateDisconnectGraceSeconds: TimeInterval = 6
    private var databaseActionIsActive = false
    private var databaseActionWaiters: [CheckedContinuation<Void, Never>] = []

    private struct TurnState {
        var roundIndex: Int
        var turnIndex: Int
        var currentTurnID: UUID?
    }

    private func storeCharacter(_ character: CharacterState, forceChange: Bool = false) {
        if var stored = storage[character.id] {
            guard forceChange || stored.character != character else { return }
            stored.character = character
            stored.revision &+= 1
            stored.lastChangedAt = syncClock.now
            storage[character.id] = stored
            return
        }
        storage[character.id] = StoredCharacter(
            character: character,
            campaignID: currentCampaignName == character.campaignName ? currentCampaignID : nil,
            now: syncClock.now,
            isLoaded: false
        )
    }

    func pendingCharacterBroadcastRevisions(campaignName: String) -> [UUID: UInt64] {
        Dictionary(uniqueKeysWithValues: storage.compactMap { id, stored in
            guard stored.campaignName == campaignName,
                  stored.revision > stored.broadcastRevision else { return nil }
            return (id, stored.revision)
        })
    }

    func queueCharacterBroadcastEvent(campaignName: String, event: String) {
        nextBroadcastEventSequence &+= 1
        let current = pendingBroadcastEvents[campaignName]
        let selectedEvent = current?.event == "campaign-updated" && event == "state-updated"
            ? "campaign-updated"
            : event
        pendingBroadcastEvents[campaignName] = (selectedEvent, nextBroadcastEventSequence)
    }

    func pendingCharacterBroadcastEvent(campaignName: String) -> (event: String, sequence: UInt64)? {
        pendingBroadcastEvents[campaignName]
    }

    func markCharacterBroadcasted(
        _ revisions: [UUID: UInt64],
        campaignName: String,
        event: String,
        eventSequence: UInt64?
    ) {
        for (id, revision) in revisions {
            guard var stored = storage[id] else { continue }
            stored.broadcastRevision = max(stored.broadcastRevision, revision)
            if stored.campaignID != currentCampaignID,
               stored.revision <= stored.persistedRevision,
               stored.revision <= stored.broadcastRevision {
                storage.removeValue(forKey: id)
            } else {
                storage[id] = stored
            }
        }
        if let eventSequence,
           let pending = pendingBroadcastEvents[campaignName],
           pending.sequence == eventSequence,
           pending.event == event {
            pendingBroadcastEvents.removeValue(forKey: campaignName)
        }
    }

    func persistQuietCharacters(force: Bool = false) async {
        guard let database else { return }
        let now = syncClock.now
        let due = storage.compactMap { id, stored -> (UUID, CharacterState, UUID, UInt64)? in
            guard let campaignID = stored.campaignID,
                  stored.revision > stored.persistedRevision,
                  stored.persistenceInFlightRevision.map({ $0 < stored.revision }) ?? true,
                  force || now - stored.lastChangedAt >= .seconds(5) else { return nil }
            return (id, stored.character, campaignID, stored.revision)
        }

        for (id, character, campaignID, revision) in due {
            guard var stored = storage[id], stored.revision >= revision else { continue }
            stored.persistenceInFlightRevision = revision
            storage[id] = stored
            do {
                let didPersist = try await performDatabaseAction {
                    guard let current = storage[id],
                          current.revision == revision,
                          current.persistedRevision < revision else {
                        return false
                    }
                    try await DatabasePersistence.persistCharacter(character, campaignID: campaignID, on: database)
                    return true
                }
                guard var latest = storage[id] else { continue }
                guard didPersist else {
                    if latest.persistenceInFlightRevision == revision {
                        latest.persistenceInFlightRevision = nil
                    }
                    storage[id] = latest
                    continue
                }
                latest.persistedRevision = max(latest.persistedRevision, revision)
                if latest.persistenceInFlightRevision == revision {
                    latest.persistenceInFlightRevision = nil
                }
                if latest.campaignID != currentCampaignID,
                   latest.revision <= latest.persistedRevision,
                   latest.revision <= latest.broadcastRevision {
                    storage.removeValue(forKey: id)
                } else {
                    storage[id] = latest
                }
            } catch {
                if var latest = storage[id], latest.persistenceInFlightRevision == revision {
                    latest.persistenceInFlightRevision = nil
                    storage[id] = latest
                }
                print("Failed to persist character update:", error)
            }
        }
    }

    func resetMemoryForTesting() {
        storage.removeAll()
        pendingBroadcastEvents.removeAll()
        campaignTurns.removeAll()
        database = nil
        currentCampaignID = nil
        currentCampaignName = nil
        currentRulesetId = nil
        currentEncounterState = .new
        currentRefereeSessionIDs = []
        databaseActionIsActive = false
        databaseActionWaiters.removeAll()
    }

    private func configuredCampaignTurnState() -> TurnState {
        guard let campaignName = currentCampaignName else {
            return TurnState(roundIndex: 1, turnIndex: 0, currentTurnID: nil)
        }
        return campaignTurns[campaignName] ?? TurnState(roundIndex: 1, turnIndex: 0, currentTurnID: nil)
    }

    private func persistConfiguredCampaignEncounter(
        currentTurnID: UUID?
    ) async throws {
        try await performDatabaseAction {
            guard let database,
                  let campaignName = currentCampaignName,
                  let campaignID = currentCampaignID,
                  let rulesetId = currentRulesetId else {
                return
            }
            let turnState = configuredCampaignTurnState()
            try await DatabasePersistence.upsertCampaign(
                name: campaignName,
                rulesetId: rulesetId,
                encounterState: currentEncounterState,
                roundIndex: turnState.roundIndex,
                turnIndex: turnState.turnIndex,
                currentTurnID: currentTurnID ?? turnState.currentTurnID,
                on: database
            )
            currentCampaignID = campaignID
        }
    }

    private func acquireDatabaseAction() async {
        if !databaseActionIsActive {
            databaseActionIsActive = true
            return
        }
        await withCheckedContinuation { continuation in
            databaseActionWaiters.append(continuation)
        }
        databaseActionIsActive = true
    }

    private func releaseDatabaseAction() {
        precondition(databaseActionIsActive)
        if databaseActionWaiters.isEmpty {
            databaseActionIsActive = false
            return
        }
        let waiter = databaseActionWaiters.removeFirst()
        waiter.resume()
    }

    private func performDatabaseAction<T>(_ action: () async throws -> T) async rethrows -> T {
        await acquireDatabaseAction()
        defer { releaseDatabaseAction() }
        return try await action()
    }

    func performDatabaseActionForTesting<T>(_ action: () async throws -> T) async rethrows -> T {
        try await performDatabaseAction(action)
    }

    func configure(
        campaignName: String,
        rulesetId: String,
        on database: any Database
    ) async throws {
        if currentCampaignID != nil {
            await persistQuietCharacters(force: true)
        }
        self.database = database
        self.currentCampaignName = campaignName
        self.currentRulesetId = rulesetId

        try await performDatabaseAction {
            guard let loaded = try await DatabasePersistence.loadCampaign(named: campaignName, on: database) else {
                currentCampaignID = try await DatabasePersistence.upsertCampaignMetadata(
                    name: campaignName,
                    rulesetId: rulesetId,
                    on: database
                )
                storage = storage.filter { $0.value.revision > $0.value.persistedRevision || $0.value.revision > $0.value.broadcastRevision }
                campaignTurns[campaignName] = TurnState(roundIndex: 1, turnIndex: 0, currentTurnID: nil)
                currentEncounterState = .new
                currentRefereeSessionIDs = []
                return
            }

            currentCampaignID = loaded.id
            currentRulesetId = loaded.rulesetId
            currentEncounterState = loaded.encounterState
            campaignTurns[campaignName] = TurnState(
                roundIndex: loaded.roundIndex,
                turnIndex: loaded.turnIndex,
                currentTurnID: loaded.currentTurnID
            )

            let loadedCharacters = try await DatabasePersistence.loadCharacters(
                campaignID: loaded.id,
                campaignName: campaignName,
                on: database
            )

            currentRefereeSessionIDs = try await DatabasePersistence.loadCampaignRefereeSessionIDs(
                campaignID: loaded.id,
                on: database
            )
            var loadedStorage = Dictionary(uniqueKeysWithValues: loadedCharacters.map {
                ($0.id, StoredCharacter(character: $0, campaignID: loaded.id, now: syncClock.now, isLoaded: true))
            })
            for (id, stored) in storage where stored.revision > stored.persistedRevision || stored.revision > stored.broadcastRevision {
                loadedStorage[id] = stored
            }
            storage = loadedStorage
            applyRefereeFlags()
            await expireStaleClaims(
                campaignName: campaignName,
                claimTimeoutMinutes: loaded.claimTimeoutMinutes
            )
        }
    }

    func rebindActiveCampaign(from oldName: String, to newName: String, rulesetId: String) {
        guard oldName != newName else {
            currentCampaignName = newName
            currentRulesetId = rulesetId
            return
        }

        currentCampaignName = newName
        currentRulesetId = rulesetId

        if let turnState = campaignTurns.removeValue(forKey: oldName) {
            campaignTurns[newName] = turnState
        }

        let affectedIDs = storage.values.filter { $0.campaignName == oldName }.map { $0.id }
        for id in affectedIDs {
            guard var state = storage[id] else { continue }
            state.campaignName = newName
            storeCharacter(state.character)
        }
    }

    func setCampaignRefereeSessionIDs(
        campaignName: String,
        refereeSessionIDs: Set<UUID>
    ) async {
        guard campaignName == currentCampaignName else { return }
        currentRefereeSessionIDs = refereeSessionIDs
        applyRefereeFlags(for: campaignName)
    }

    private func parseStandardDie(_ spec: String?) -> (count: Int, sides: Int)? {
        guard let spec,
              let match = spec.trimmingCharacters(in: .whitespacesAndNewlines)
                .wholeMatch(of: /(\d+)[dD](\d+)/) else {
            return nil
        }
        guard let count = Int(match.output.1),
              let sides = Int(match.output.2),
              count > 0,
              sides > 0 else {
            return nil
        }
        return (count, sides)
    }

    private func rolledInitiativeValue(standardDie: String?, bonus: Int) -> Int? {
        guard let die = parseStandardDie(standardDie) else { return nil }
        let roll = (0..<die.count).reduce(0) { partialResult, _ in
            partialResult + Int.random(in: 1...die.sides)
        }
        return roll + bonus
    }

    func autoRollUnsetInitiativeForReferee(campaignName: String, standardDie: String?) {
        autoRollUnsetInitiative(campaignName: campaignName, standardDie: standardDie, refereeOnly: true)
    }

    private func autoRollUnsetInitiativeForAll(campaignName: String, standardDie: String?) {
        autoRollUnsetInitiative(campaignName: campaignName, standardDie: standardDie, refereeOnly: false)
    }

    private func autoRollUnsetInitiative(
        campaignName: String,
        standardDie: String?,
        refereeOnly: Bool
    ) {
        let candidates = storage.values.filter {
            $0.campaignName == campaignName &&
            (!refereeOnly || $0.isReferee) &&
            $0.initiative == nil &&
            $0.useAppInitiativeRoll
        }
        var processedGroupIds = Set<UUID>()
        for state in candidates {
            if let groupId = state.initiativeGroupId {
                guard processedGroupIds.insert(groupId).inserted else { continue }
                let groupMembers = storage.values.filter {
                    $0.campaignName == campaignName &&
                    (!refereeOnly || $0.isReferee) &&
                    $0.initiativeGroupId == groupId &&
                    $0.initiative == nil &&
                    $0.useAppInitiativeRoll
                }
                guard !groupMembers.isEmpty,
                      let roll = rolledInitiativeValue(standardDie: standardDie, bonus: groupMembers[0].initiativeBonus) else {
                    continue
                }
                for member in groupMembers {
                    let updated = {
                        var updated = member.character
                        updated.initiative = Double(roll)
                        return updated
                    }()
                    storeCharacter(updated)
                }
                continue
            }
            guard let roll = rolledInitiativeValue(standardDie: standardDie, bonus: state.initiativeBonus) else {
                continue
            }
            var updated = state.character
            updated.initiative = Double(roll)
            storeCharacter(updated)
        }
    }

    func isRefereeSession(_ ownerId: UUID) -> Bool {
        currentRefereeSessionIDs.contains(ownerId)
    }

    private func applyRefereeFlags(for campaignName: String? = nil) {
        let targetCampaignName = campaignName ?? currentCampaignName
        for (_, var state) in storage {
            guard targetCampaignName == nil || state.campaignName == targetCampaignName else { continue }
            let isReferee = isRefereeSession(state.ownerId)
            state.isReferee = isReferee
            if !isReferee {
                state.isHidden = false
                state.revealOnTurn = false
            }
            storeCharacter(state.character)
        }
    }

    func upsertCharacter(
        id: UUID?,
        campaignName: String,
        ownerId: UUID,
        ownerName: String,
        characterName: String,
        tokenDescription: String? = nil,
        referenceUrl: String? = nil,
        statBlockId: String? = nil,
        initiative: Double?,
        initiativeGroupId: UUID? = nil,
        initiativeGroupIndex: Int? = nil,
        stats: [StatEntry]?,
        currency: [CurrencyAmount]? = nil,
        inventory: [InventoryEntry]? = nil,
        revealStats: Bool?,
        autoSkipTurn: Bool?,
        useAppInitiativeRoll: Bool?,
        initiativeBonus: Int?,
        isHidden: Bool?,
        revealOnTurn: Bool?,
        conditions: Set<String>?
    ) async -> PlayerView {
        let resolvedId = id ?? UUID()
        var state = storage[resolvedId]?.character ?? CharacterState(
            id: resolvedId,
            campaignName: campaignName,
            ownerId: ownerId,
            ownerName: ownerName,
            referenceUrl: referenceUrl,
            statBlockId: statBlockId,
            claimedSessionId: nil,
            claimedDisplayName: nil,
            claimedAt: nil,
            isReferee: isRefereeSession(ownerId),
            isClaimable: false,
            characterName: characterName,
            tokenDescription: tokenDescription,
            initiative: initiative,
            initiativeGroupId: initiativeGroupId,
            initiativeGroupIndex: initiativeGroupIndex,
            stats: stats.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.key, $0) }) } ?? [:],
            currency: currency ?? [],
            inventory: inventory ?? [],
            revealStats: revealStats ?? false,
            autoSkipTurn: autoSkipTurn ?? false,
            useAppInitiativeRoll: useAppInitiativeRoll ?? true,
            initiativeBonus: initiativeBonus ?? 0,
            isHidden: isHidden ?? false,
            revealOnTurn: revealOnTurn ?? false,
            conditions: []
        )

        state.campaignName = campaignName
        state.ownerId = ownerId
        state.ownerName = ownerName
        if let referenceUrl = referenceUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !referenceUrl.isEmpty {
            state.referenceUrl = referenceUrl
        }
        if let statBlockId = statBlockId?.trimmingCharacters(in: .whitespacesAndNewlines), !statBlockId.isEmpty {
            state.statBlockId = statBlockId
        }
        state.characterName = characterName
        if let tokenDescription {
            let trimmed = tokenDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            state.tokenDescription = trimmed.isEmpty ? nil : trimmed
        }
        state.initiative = initiative
        if let initiativeGroupId {
            state.initiativeGroupId = initiativeGroupId
        }
        if let initiativeGroupIndex {
            state.initiativeGroupIndex = initiativeGroupIndex
        }
        if let stats {
            state.stats = Dictionary(uniqueKeysWithValues: stats.map { ($0.key, $0) })
        }
        if let currency {
            state.currency = currency
        }
        if let inventory {
            state.inventory = inventory
        }
        if let revealStats {
            state.revealStats = revealStats
        }
        if let autoSkipTurn {
            state.autoSkipTurn = autoSkipTurn
        }
        if let useAppInitiativeRoll {
            state.useAppInitiativeRoll = useAppInitiativeRoll
        }
        if let initiativeBonus {
            state.initiativeBonus = initiativeBonus
        }
        if let isHidden {
            state.isHidden = isHidden
        }
        if let revealOnTurn {
            state.revealOnTurn = revealOnTurn
        }
        state.isReferee = isRefereeSession(ownerId)
        if !state.isReferee {
            state.isHidden = false
            state.revealOnTurn = false
        }
        if let conditions {
            state.conditions = conditions
        }
        if state.claimedSessionId == nil, !state.isReferee {
            state.claimedSessionId = ownerId
            state.claimedDisplayName = ownerName
            state.claimedAt = Date()
        }
        storeCharacter(state)
        reselectFirstTurnIfOpen(campaignName: campaignName)
        return view(from: state)
    }

    func renameCharacter(id: UUID, characterName: String) async {
        guard var state = storage[id]?.character else { return }
        state.characterName = characterName
        storeCharacter(state)
    }

    private func turnState(for campaignName: String) -> TurnState {
        if let existing = campaignTurns[campaignName] {
            return existing
        }
        let initial = TurnState(roundIndex: 1, turnIndex: 0, currentTurnID: nil)
        campaignTurns[campaignName] = initial
        return initial
    }

    private func alignTurnStateToCurrentTurnID(
        turnState: inout TurnState,
        candidates: [CharacterState]
    ) {
        guard !candidates.isEmpty else { return }

        if let currentTurnID = turnState.currentTurnID,
           let index = candidates.firstIndex(where: { $0.id == currentTurnID }) {
            turnState.turnIndex = index
        }

        if turnState.turnIndex >= candidates.count {
            turnState.turnIndex = 0
        }
    }

    private func saveTurnState(_ state: TurnState, for campaignName: String) {
        campaignTurns[campaignName] = state
    }

    func characters(for ownerId: UUID, campaignName: String) -> [PlayerView] {
        storage.values
            .filter {
                $0.campaignName == campaignName &&
                $0.claimedSessionId == ownerId
            }
            .map { view(from: $0.character) }
            .sorted { $0.name < $1.name }
    }

    func allCharacters(campaignName: String) -> [PlayerView] {
        sortedViews(campaignName: campaignName, includeHidden: true)
    }

    func get(name: String, campaignName: String) -> CharacterState? {
        storage.values.first(where: { $0.campaignName == campaignName && $0.characterName == name })?.character
    }

    func all(campaignName: String) -> [String: CharacterState] {
        Dictionary(
            uniqueKeysWithValues: storage.values
                .filter { $0.campaignName == campaignName }
                .map { ($0.characterName, $0.character) }
        )
    }

    func clear() async {
        do {
            try await performDatabaseAction {
                guard let campaignName = currentCampaignName else { return }
                let characterIDs = storage.compactMap { id, stored in
                    stored.campaignName == campaignName ? id : nil
                }
                for id in characterIDs {
                    storage.removeValue(forKey: id)
                }
                campaignTurns.removeValue(forKey: campaignName)
                if let database, let campaignID = currentCampaignID {
                    try await DatabasePersistence.deleteCampaignCharacters(campaignID: campaignID, on: database)
                }
            }
        } catch {
            print("Failed to clear campaign characters:", error)
        }
    }

    func resetForNewEncounter(campaignName: String) async {
        let entries = storage.filter { $0.value.campaignName == campaignName }
        var idsToRemove: [UUID] = []
        for (id, state) in entries {
            if state.isReferee {
                idsToRemove.append(id)
                continue
            }
            var updated = state.character
            updated.initiative = nil
            storeCharacter(updated)
        }
        for id in idsToRemove {
            storage.removeValue(forKey: id)
        }
        resetTurnState(campaignName: campaignName)
        if let database, currentCampaignID != nil {
            for id in idsToRemove {
                do {
                    try await performDatabaseAction {
                        try await DatabasePersistence.deleteCharacter(id: id, on: database)
                    }
                } catch {
                    print("Failed to delete referee character during encounter reset:", error)
                }
            }
        }
    }

    func resetTurnState(campaignName: String, roundIndex: Int = 1, turnIndex: Int = 0) {
        let updated = TurnState(roundIndex: roundIndex, turnIndex: turnIndex, currentTurnID: nil)
        saveTurnState(updated, for: campaignName)
    }

    func deleteCharacter(id: UUID) async -> Bool {
        if storage.removeValue(forKey: id) != nil {
            if let database {
                do {
                    try await performDatabaseAction {
                        try await DatabasePersistence.deleteCharacter(id: id, on: database)
                    }
                } catch {
                    print("Failed to delete character:", error)
                }
            }
            return true
        }
        return false
    }

    func ownerId(for id: UUID) -> UUID? {
        storage[id]?.ownerId
    }

    func ownerName(for ownerId: UUID, campaignName: String) -> String? {
        storage.values.first {
            $0.campaignName == campaignName && $0.ownerId == ownerId
        }?.ownerName
    }

    func characterState(for id: UUID) async -> CharacterState? {
        storage[id]?.character
    }

    func replaceCharacterState(_ state: CharacterState, isPersisted: Bool = false) async throws -> PlayerView {
        storeCharacter(state)
        if isPersisted, var stored = storage[state.id] {
            stored.persistedRevision = stored.revision
            storage[state.id] = stored
        }
        return view(from: state)
    }

    func performDatabaseActionAndMutateCharacterState(
        id: UUID,
        campaignName: String,
        transform: @Sendable (CharacterState) throws -> (character: CharacterState, relatedItems: [InventoryEntry]),
        action: (CharacterState, [InventoryEntry]) async throws -> Void
    ) async throws -> (character: PlayerView, relatedItems: [InventoryEntry]) {
        try await performDatabaseAction {
            guard let stored = storage[id], stored.campaignName == campaignName else {
                throw Abort(.notFound, reason: "Character not found.")
            }
            let result = try transform(stored.character)
            try await action(result.character, result.relatedItems)
            storeCharacter(result.character)
            if var updated = storage[id] {
                updated.persistedRevision = updated.revision
                storage[id] = updated
            }
            return (view(from: storage[id]?.character ?? result.character), result.relatedItems)
        }
    }

    func applyInventoryOperations(
        id: UUID,
        campaignName: String,
        operations: [InventoryListOperation]
    ) async throws -> PlayerView {
        try await performDatabaseAction {
            guard let stored = storage[id], stored.campaignName == campaignName else {
                throw Abort(.notFound, reason: "Character not found.")
            }
            var inventory = stored.inventory
            for operation in operations {
                switch operation.action {
                case "upsert":
                    guard let entry = operation.entry, let itemID = entry.id,
                          operation.itemId == nil || operation.itemId == itemID else {
                        throw Abort(.badRequest, reason: "An upsert operation requires an item entry with a matching id.")
                    }
                    let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else {
                        throw Abort(.badRequest, reason: "Inventory item name is required.")
                    }
                    let normalized = InventoryEntry(
                        id: itemID,
                        name: name,
                        quantity: max(1, entry.quantity),
                        value: entry.value,
                        weight: entry.weight,
                        url: normalizedInventoryText(entry.url),
                        category: normalizedInventoryText(entry.category),
                        containerId: entry.containerId,
                        isContainer: entry.isContainer
                    )
                    if let index = inventory.firstIndex(where: { $0.id == itemID }) {
                        inventory[index] = normalized
                    } else {
                        inventory.append(normalized)
                    }
                case "remove":
                    guard let itemID = operation.itemId else {
                        throw Abort(.badRequest, reason: "A remove operation requires an item id.")
                    }
                    inventory.removeAll { $0.id == itemID }
                default:
                    throw Abort(.badRequest, reason: "Inventory operation must be 'upsert' or 'remove'.")
                }
            }
            var updated = stored.character
            updated.inventory = inventory
            storeCharacter(updated)
            return view(from: storage[id]!.character)
        }
    }

    private func normalizedInventoryText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    func adjustCharacterStat(
        id: UUID,
        statID: String,
        adjustment: Int,
        campaignName: String,
        sessionID: UUID,
        isReferee: Bool,
        supportsTempHP: Bool,
        allowNegativeHealth: Bool
    ) async throws {
        guard var state = storage[id], state.campaignName == campaignName else {
            throw Abort(.notFound, reason: "Character not found.")
        }
        guard isReferee || state.ownerId == sessionID || state.claimedSessionId == sessionID else {
            throw Abort(.forbidden, reason: "Character is not controlled by the current session.")
        }
        guard var stat = state.stats[statID] else {
            throw Abort(.notFound, reason: "Character stat not found.")
        }

        if supportsTempHP, statID == "HP", adjustment < 0,
           var tempHP = state.stats["TempHP"] {
            var damage = adjustment == Int.min ? Int.max : -adjustment
            let absorbed = min(max(0, tempHP.current), damage)
            tempHP = StatEntry(key: "TempHP", current: max(0, tempHP.current - absorbed), max: tempHP.max)
            damage -= absorbed
            let hpResult = stat.current.subtractingReportingOverflow(damage)
            let nextHP = hpResult.overflow ? Int.min : hpResult.partialValue
            stat = StatEntry(
                key: statID,
                current: min(stat.max, allowNegativeHealth ? nextHP : max(0, nextHP)),
                max: stat.max
            )
            state.stats["TempHP"] = tempHP
        } else {
            let sum = stat.current.addingReportingOverflow(adjustment)
            let adjusted = sum.overflow
                ? (adjustment > 0 ? Int.max : Int.min)
                : sum.partialValue
            let current = statID == "TempHP"
                ? max(0, adjusted)
                : min(stat.max, allowNegativeHealth ? adjusted : max(0, adjusted))
            stat = StatEntry(key: statID, current: current, max: stat.max)
        }
        state.stats[statID] = stat
        storeCharacter(state.character)
    }

    func setCharacterInitiative(
        id: UUID,
        initiative: Double?,
        campaignName: String,
        sessionID: UUID,
        isReferee: Bool
    ) async throws -> (character: PlayerView, currentTurnChanged: Bool) {
        guard var state = storage[id], state.campaignName == campaignName else {
            throw Abort(.notFound, reason: "Character not found.")
        }
        guard isReferee || state.ownerId == sessionID || state.claimedSessionId == sessionID else {
            throw Abort(.forbidden, reason: "Character is not controlled by the current session.")
        }
        state.initiative = initiative
        storeCharacter(state.character)
        let currentTurnChanged = reselectFirstTurnIfOpen(campaignName: campaignName)
        return (view(from: storage[id]!.character), currentTurnChanged)
    }

    func beginInitiativePhase(campaignName: String, standardDie: String?) -> EncounterState {
        currentEncounterState = .rolling
        resetTurnState(campaignName: campaignName)
        autoRollUnsetInitiativeForReferee(campaignName: campaignName, standardDie: standardDie)
        if allInitiativesAreSet(campaignName: campaignName) {
            currentEncounterState = .active
            resetTurnState(campaignName: campaignName)
        }
        return currentEncounterState
    }

    func completeInitiativePhaseIfReady(campaignName: String) -> Bool {
        guard currentEncounterState == .rolling,
              allInitiativesAreSet(campaignName: campaignName) else {
            return false
        }
        currentEncounterState = .active
        resetTurnState(campaignName: campaignName)
        return true
    }

    func forceActivateEncounter(campaignName: String, standardDie: String?) {
        autoRollUnsetInitiativeForAll(campaignName: campaignName, standardDie: standardDie)
        currentEncounterState = .active
        resetTurnState(campaignName: campaignName)
    }

    private func allInitiativesAreSet(campaignName: String) -> Bool {
        initiativeParticipants(campaignName: campaignName).allSatisfy { $0.initiative != nil }
    }

    private func initiativeParticipants(campaignName: String) -> [CharacterState] {
        sortedStates(
            campaignName: campaignName,
            includeHidden: false,
            includeRevealOnTurn: true
        )
    }

    @discardableResult
    private func reselectFirstTurnIfOpen(campaignName: String) -> Bool {
        var turnState = turnState(for: campaignName)
        guard currentEncounterState == .active,
              turnState.roundIndex == 1,
              turnState.turnIndex == 0,
              let first = visibleTurnCandidates(campaignName: campaignName).first else {
            return false
        }
        let didChange = turnState.currentTurnID != first.id
        turnState.currentTurnID = first.id
        turnState.turnIndex = 0
        saveTurnState(turnState, for: campaignName)
        return didChange
    }

    func setCharacterConditions(
        id: UUID,
        conditions: Set<String>,
        campaignName: String,
        sessionID: UUID,
        isReferee: Bool
    ) async throws -> PlayerView {
        guard var state = storage[id], state.campaignName == campaignName else {
            throw Abort(.notFound, reason: "Character not found.")
        }
        guard isReferee || state.ownerId == sessionID || state.claimedSessionId == sessionID else {
            throw Abort(.forbidden, reason: "Character is not controlled by the current session.")
        }
        state.conditions = conditions
        storeCharacter(state.character)
        return view(from: storage[id]!.character)
    }

    func renameOwner(ownerId: UUID, newName: String, campaignName: String) async {
        for (_, var state) in storage {
            guard state.campaignName == campaignName, state.ownerId == ownerId else { continue }
            state.ownerName = newName
            if state.claimedSessionId == ownerId {
                state.claimedDisplayName = newName
            }
            storeCharacter(state.character)
        }
    }

    func claimCharacter(id: UUID, ownerId: UUID, ownerName: String, campaignName: String) async throws -> PlayerView {
        guard var state = storage[id], state.campaignName == campaignName else {
            throw Abort(.notFound)
        }
        if let claimedSessionId = state.claimedSessionId, claimedSessionId != ownerId {
            throw Abort(.conflict, reason: "Character is already claimed.")
        }
        state.ownerId = ownerId
        state.lastPlayedByName = ownerName
        state.claimedSessionId = ownerId
        state.claimedDisplayName = ownerName
        state.claimedAt = Date()
        state.isReferee = isRefereeSession(ownerId)
        state.isClaimable = false
        storeCharacter(state.character)
        return view(from: state.character)
    }

    func releaseCharacter(id: UUID, ownerId: UUID, campaignName: String) async throws -> PlayerView {
        guard var state = storage[id], state.campaignName == campaignName else {
            throw Abort(.notFound)
        }
        guard state.claimedSessionId == ownerId else {
            throw Abort(.conflict, reason: "Character is not claimed by the current session.")
        }
        state.claimedSessionId = nil
        state.claimedDisplayName = nil
        state.claimedAt = nil
        state.isClaimable = true
        storeCharacter(state.character)
        return view(from: state.character)
    }

    func forceReleaseCharacter(id: UUID, campaignName: String) async throws -> PlayerView {
        guard var state = storage[id], state.campaignName == campaignName else {
            throw Abort(.notFound)
        }
        state.claimedSessionId = nil
        state.claimedDisplayName = nil
        state.claimedAt = nil
        state.isClaimable = true
        storeCharacter(state.character)
        return view(from: state.character)
    }

    func releaseCharacterToPool(id: UUID, campaignName: String) async throws -> PlayerView {
        guard var state = storage[id], state.campaignName == campaignName else {
            throw Abort(.notFound)
        }
        guard state.isReferee else {
            throw Abort(.conflict, reason: "Only referee-owned characters can be released to the claim pool.")
        }
        state.claimedSessionId = nil
        state.claimedDisplayName = nil
        state.claimedAt = nil
        state.isClaimable = true
        storeCharacter(state.character)
        return view(from: state.character)
    }

    func releaseClaims(for ownerId: UUID, campaignName: String) async {
        for (_, var state) in storage {
            guard state.campaignName == campaignName, state.claimedSessionId == ownerId else { continue }
            state.claimedSessionId = nil
            state.claimedDisplayName = nil
            state.claimedAt = nil
            state.isClaimable = true
            storeCharacter(state.character)
        }
    }

    func debugSetClaimTimestamp(id: UUID, claimedAt: Date?) async {
        guard var state = storage[id] else { return }
        state.claimedAt = claimedAt
        storeCharacter(state.character)
    }

    func touchClaims(
        for ownerId: UUID,
        campaignName: String,
        claimTimeoutMinutes: Int
    ) async {
        for (_, var state) in storage {
            guard state.campaignName == campaignName, state.claimedSessionId == ownerId else { continue }
            if claimTimeoutMinutes == 0 {
                state.claimedAt = Date().addingTimeInterval(immediateDisconnectGraceSeconds)
            } else {
                state.claimedAt = Date()
            }
            storeCharacter(state.character)
        }
    }

    func expireStaleClaims(campaignName: String, claimTimeoutMinutes: Int) async {
        guard claimTimeoutMinutes >= 0 else {
            return
        }
        let cutoff = claimTimeoutMinutes == 0
            ? Date()
            : Date().addingTimeInterval(-Double(claimTimeoutMinutes * 60))
        for (_, var state) in storage {
            guard state.campaignName == campaignName else { continue }
            guard state.claimedSessionId != nil else { continue }
            if let claimedAt = state.claimedAt, claimedAt > cutoff {
                continue
            }
            state.claimedSessionId = nil
            state.claimedDisplayName = nil
            state.claimedAt = nil
            storeCharacter(state.character)
        }
    }

    func setConditions(name: String, conditions: Set<String>, campaignName: String) async {
        guard let existingId = storage.values.first(where: { $0.campaignName == campaignName && $0.characterName == name })?.id else {
            _ = await upsertCharacter(
                id: nil,
                campaignName: campaignName,
                ownerId: UUID(),
                ownerName: name,
                characterName: name,
                initiative: nil,
                stats: [],
                currency: nil,
                inventory: nil,
                revealStats: false,
                autoSkipTurn: false,
                useAppInitiativeRoll: true,
                initiativeBonus: 0,
                isHidden: false,
                revealOnTurn: false,
                conditions: conditions
            )
            return
        }
        let existingOwnerId = storage[existingId]?.ownerId ?? UUID()
        _ = await upsertCharacter(
            id: existingId,
            campaignName: campaignName,
            ownerId: existingOwnerId,
            ownerName: name,
            characterName: name,
            initiative: storage[existingId]?.initiative,
            stats: storage[existingId]?.stats.map { $0.value },
            currency: storage[existingId]?.currency,
            inventory: storage[existingId]?.inventory,
            revealStats: storage[existingId]?.revealStats,
            autoSkipTurn: storage[existingId]?.autoSkipTurn,
            useAppInitiativeRoll: storage[existingId]?.useAppInitiativeRoll,
            initiativeBonus: storage[existingId]?.initiativeBonus,
            isHidden: storage[existingId]?.isHidden,
            revealOnTurn: storage[existingId]?.revealOnTurn,
            conditions: conditions
        )
    }

    func addCondition(name: String, condition: String, campaignName: String) async {
        guard let existingId = storage.values.first(where: { $0.campaignName == campaignName && $0.characterName == name })?.id else {
            _ = await upsertCharacter(
                id: nil,
                campaignName: campaignName,
                ownerId: UUID(),
                ownerName: name,
                characterName: name,
                initiative: nil,
                stats: [],
                currency: nil,
                inventory: nil,
                revealStats: false,
                autoSkipTurn: false,
                useAppInitiativeRoll: true,
                initiativeBonus: 0,
                isHidden: false,
                revealOnTurn: false,
                conditions: [condition]
            )
            return
        }
        var conditions = storage[existingId]?.conditions ?? []
        conditions.insert(condition)
        let existingOwnerId = storage[existingId]?.ownerId ?? UUID()
        _ = await upsertCharacter(
            id: existingId,
            campaignName: campaignName,
            ownerId: existingOwnerId,
            ownerName: name,
            characterName: name,
            initiative: storage[existingId]?.initiative,
            stats: storage[existingId]?.stats.map { $0.value },
            currency: storage[existingId]?.currency,
            inventory: storage[existingId]?.inventory,
            revealStats: storage[existingId]?.revealStats,
            autoSkipTurn: storage[existingId]?.autoSkipTurn,
            useAppInitiativeRoll: storage[existingId]?.useAppInitiativeRoll,
            initiativeBonus: storage[existingId]?.initiativeBonus,
            isHidden: storage[existingId]?.isHidden,
            revealOnTurn: storage[existingId]?.revealOnTurn,
            conditions: conditions
        )
    }

    func removeCondition(name: String, condition: String, campaignName: String) async {
        guard let existingId = storage.values.first(where: { $0.campaignName == campaignName && $0.characterName == name })?.id else {
            return
        }
        var conditions = storage[existingId]?.conditions ?? []
        conditions.remove(condition)
        let existingOwnerId = storage[existingId]?.ownerId ?? UUID()
        _ = await upsertCharacter(
            id: existingId,
            campaignName: campaignName,
            ownerId: existingOwnerId,
            ownerName: name,
            characterName: name,
            initiative: storage[existingId]?.initiative,
            stats: storage[existingId]?.stats.map { $0.value },
            currency: storage[existingId]?.currency,
            inventory: storage[existingId]?.inventory,
            revealStats: storage[existingId]?.revealStats,
            autoSkipTurn: storage[existingId]?.autoSkipTurn,
            useAppInitiativeRoll: storage[existingId]?.useAppInitiativeRoll,
            initiativeBonus: storage[existingId]?.initiativeBonus,
            isHidden: storage[existingId]?.isHidden,
            revealOnTurn: storage[existingId]?.revealOnTurn,
            conditions: conditions
        )
    }

    func setVisibility(
        id: UUID,
        isHidden: Bool?,
        revealOnTurn: Bool?
    ) async -> PlayerView? {
        guard var state = storage[id] else { return nil }
        let campaignName = state.campaignName
        let previousCandidates = sortedStates(
            campaignName: campaignName,
            includeHidden: false,
            includeRevealOnTurn: true
        )
        let previousTurnState = turnState(for: campaignName)
        let previousIndex = min(previousTurnState.turnIndex, max(previousCandidates.count - 1, 0))
        let previousCurrentId = previousTurnState.currentTurnID
            ?? (previousCandidates.isEmpty ? nil : previousCandidates[previousIndex].id)
        if !state.isReferee {
            state.isHidden = false
            state.revealOnTurn = false
            storeCharacter(state.character)
            return view(from: state.character)
        }
        if let isHidden {
            state.isHidden = isHidden
        }
        if let revealOnTurn {
            state.revealOnTurn = revealOnTurn
        }
        storeCharacter(state.character)
        if let previousCurrentId {
            let updatedCandidates = sortedStates(
                campaignName: campaignName,
                includeHidden: false,
                includeRevealOnTurn: true
            )
            if let newIndex = updatedCandidates.firstIndex(where: { $0.id == previousCurrentId }) {
                var updatedTurnState = previousTurnState
                updatedTurnState.turnIndex = newIndex
                updatedTurnState.currentTurnID = previousCurrentId
                saveTurnState(updatedTurnState, for: campaignName)
            } else if updatedCandidates.isEmpty {
                var updatedTurnState = previousTurnState
                updatedTurnState.turnIndex = 0
                updatedTurnState.currentTurnID = nil
                saveTurnState(updatedTurnState, for: campaignName)
            }
        }
        return view(from: state.character)
    }

    func setCurrentTurn(campaignName: String, characterId: UUID, encounterState: EncounterState) async -> TurnStateUpdate {
        guard var target = storage[characterId], target.campaignName == campaignName else {
            let turnState = turnState(for: campaignName)
            return TurnStateUpdate(round: turnState.roundIndex, currentTurnId: turnState.currentTurnID, revealedCharacter: nil)
        }

        var revealedCharacter: PlayerView?
        if target.isHidden {
            target.isHidden = false
            target.revealOnTurn = false
            storeCharacter(target.character)
            revealedCharacter = view(from: target.character)
        }

        let candidates = sortedStates(
            campaignName: campaignName,
            includeHidden: false,
            includeRevealOnTurn: true
        )
        if let index = candidates.firstIndex(where: { $0.id == target.id }) {
            var turnState = turnState(for: campaignName)
            turnState.turnIndex = index
            turnState.currentTurnID = target.id
            saveTurnState(turnState, for: campaignName)
        }

        let turnState = turnState(for: campaignName)
        return TurnStateUpdate(
            round: turnState.roundIndex,
            currentTurnId: turnState.currentTurnID,
            revealedCharacter: revealedCharacter
        )
    }

    private func view(from state: CharacterState) -> PlayerView {
        PlayerView(
            id: state.id,
            ownerId: state.ownerId,
            ownerName: state.ownerName,
            referenceUrl: state.referenceUrl,
            statBlockId: state.statBlockId,
            initiativeGroupId: state.initiativeGroupId,
            lastPlayedByName: state.lastPlayedByName,
            claimedSessionId: state.claimedSessionId,
            claimedDisplayName: state.claimedDisplayName,
            claimedAt: state.claimedAt,
            name: state.characterName,
            tokenDescription: state.tokenDescription,
            initiative: state.initiative,
            stats: state.stats.values.sorted { $0.key < $1.key },
            currency: state.currency,
            inventory: state.inventory,
            revealStats: state.revealStats,
            autoSkipTurn: state.autoSkipTurn,
            useAppInitiativeRoll: state.useAppInitiativeRoll,
            initiativeBonus: state.initiativeBonus,
            isHidden: state.isHidden,
            revealOnTurn: state.revealOnTurn,
            conditions: Array(state.conditions).sorted(),
            isReferee: state.isReferee,
            isClaimable: state.isClaimable
        )
    }

    private func visibleTurnCandidates(campaignName: String) -> [CharacterState] {
        sortedStates(
            campaignName: campaignName,
            includeHidden: false,
            includeRevealOnTurn: true
        )
        .filter { $0.initiative != nil }
    }

    private func advanceTurnStatePastAutoSkip(
        _ turnState: inout TurnState,
        candidates: [CharacterState]
    ) -> Bool {
        guard !candidates.isEmpty else { return false }
        var attempts = 0
        while attempts < candidates.count && candidates[turnState.turnIndex].autoSkipTurn {
            if turnState.turnIndex + 1 >= candidates.count {
                turnState.roundIndex += 1
                turnState.turnIndex = 0
            } else {
                turnState.turnIndex += 1
            }
            attempts += 1
        }
        return attempts < candidates.count
    }

    private func sortedStates(
        campaignName: String,
        includeHidden: Bool,
        includeRevealOnTurn: Bool
    ) -> [CharacterState] {
        storage.values
            .filter { state in
                guard state.campaignName == campaignName else { return false }
                if includeHidden {
                    return true
                }
                if state.isHidden {
                    return includeRevealOnTurn && state.revealOnTurn
                }
                return true
            }
            .map(\.character)
            .sorted(by: compareTurnOrder)
    }

    private func compareTurnOrder(_ a: CharacterState, _ b: CharacterState) -> Bool {
        let leftInitiative = a.initiative ?? -Double.greatestFiniteMagnitude
        let rightInitiative = b.initiative ?? -Double.greatestFiniteMagnitude
        if leftInitiative != rightInitiative {
            return leftInitiative > rightInitiative
        }
        if a.isReferee != b.isReferee {
            return !a.isReferee && b.isReferee
        }
        if let leftGroupId = a.initiativeGroupId,
           let rightGroupId = b.initiativeGroupId,
           leftGroupId == rightGroupId {
            let leftGroupIndex = a.initiativeGroupIndex ?? Int.max
            let rightGroupIndex = b.initiativeGroupIndex ?? Int.max
            if leftGroupIndex != rightGroupIndex {
                return leftGroupIndex < rightGroupIndex
            }
        }
        if a.ownerName == b.ownerName {
            return a.characterName.localizedStandardCompare(b.characterName) == .orderedAscending
        }
        let ownerComparison = a.ownerName.localizedStandardCompare(b.ownerName)
        if ownerComparison != .orderedSame {
            return ownerComparison == .orderedAscending
        }
        return a.characterName.localizedStandardCompare(b.characterName) == .orderedAscending
    }

    func rollInitiativeForCharacter(id: UUID, standardDie: String?) async -> PlayerView? {
        guard var state = storage[id] else { return nil }
        guard state.initiative == nil else { return view(from: state.character) }
        guard state.useAppInitiativeRoll else { return view(from: state.character) }
        guard let roll = rolledInitiativeValue(standardDie: standardDie, bonus: state.initiativeBonus) else {
            return view(from: state.character)
        }

        if let groupId = state.initiativeGroupId {
            let groupMembers = storage.values.filter {
                $0.campaignName == state.campaignName &&
                $0.initiativeGroupId == groupId &&
                $0.useAppInitiativeRoll
            }
            state.initiative = Double(roll)
            storeCharacter(state.character)
            for member in groupMembers {
                var updated = member.character
                updated.initiative = Double(roll)
                storeCharacter(updated)
            }
            reselectFirstTurnIfOpen(campaignName: state.campaignName)
            guard let updatedState = storage[id] else { return view(from: state.character) }
            return view(from: updatedState.character)
        }

        state.initiative = Double(roll)
        storeCharacter(state.character)
        reselectFirstTurnIfOpen(campaignName: state.campaignName)
        return view(from: state.character)
    }

    private func sortedViews(
        campaignName: String,
        includeHidden: Bool
    ) -> [PlayerView] {
        sortedStates(campaignName: campaignName, includeHidden: includeHidden, includeRevealOnTurn: false)
            .map { view(from: $0) }
    }

    func state(campaignName: String, includeHidden: Bool, encounterState: EncounterState) async -> GameState {
        currentEncounterState = encounterState
        var players = sortedViews(campaignName: campaignName, includeHidden: includeHidden)
        let turnCandidates = visibleTurnCandidates(campaignName: campaignName)
        var turnState = turnState(for: campaignName)
        alignTurnStateToCurrentTurnID(turnState: &turnState, candidates: turnCandidates)

        if encounterState == .new {
            if campaignName == currentCampaignName {
                do {
                    try await persistConfiguredCampaignEncounter(currentTurnID: nil)
                } catch {
                    print("Failed to persist new encounter state:", error)
                }
            }
            return GameState(
                round: turnState.roundIndex,
                encounterState: encounterState,
                currentTurnId: nil,
                currentTurnName: nil,
                players: players
            )
        }

        if encounterState == .rolling {
            turnState.roundIndex = 1
            turnState.turnIndex = 0
            turnState.currentTurnID = nil
            saveTurnState(turnState, for: campaignName)
            if campaignName == currentCampaignName {
                do {
                    try await persistConfiguredCampaignEncounter(currentTurnID: nil)
                } catch {
                    print("Failed to persist initiative phase state:", error)
                }
            }
            return GameState(
                round: 1,
                encounterState: encounterState,
                currentTurnId: nil,
                currentTurnName: nil,
                players: players
            )
        }

        if turnCandidates.isEmpty {
            turnState.roundIndex = 1
            turnState.turnIndex = 0
            turnState.currentTurnID = nil
            saveTurnState(turnState, for: campaignName)
            if campaignName == currentCampaignName {
                do {
                    try await persistConfiguredCampaignEncounter(currentTurnID: nil)
                } catch {
                    print("Failed to persist empty encounter state:", error)
                }
            }
            return GameState(
                round: turnState.roundIndex,
                encounterState: encounterState,
                currentTurnId: nil,
                currentTurnName: nil,
                players: players
            )
        }

        if turnState.turnIndex >= turnCandidates.count {
            turnState.turnIndex = 0
            turnState.currentTurnID = turnCandidates.first?.id
        }

        if encounterState == .active,
           !advanceTurnStatePastAutoSkip(&turnState, candidates: turnCandidates) {
            turnState.currentTurnID = nil
            saveTurnState(turnState, for: campaignName)
            if campaignName == currentCampaignName {
                do {
                    try await persistConfiguredCampaignEncounter(currentTurnID: nil)
                } catch {
                    print("Failed to persist skipped encounter state:", error)
                }
            }
            return GameState(
                round: turnState.roundIndex,
                encounterState: encounterState,
                currentTurnId: nil,
                currentTurnName: nil,
                players: players
            )
        }

        guard turnState.turnIndex < turnCandidates.count else {
            return GameState(
                round: turnState.roundIndex,
                encounterState: encounterState,
                currentTurnId: nil,
                currentTurnName: nil,
                players: players
            )
        }
        let currentPlayer = turnCandidates[turnState.turnIndex]
        if encounterState == .active && currentPlayer.isHidden && currentPlayer.revealOnTurn {
            var updated = currentPlayer
            updated.isHidden = false
            updated.revealOnTurn = false
            storeCharacter(updated)
            players = sortedViews(campaignName: campaignName, includeHidden: includeHidden)
        }

        turnState.currentTurnID = currentPlayer.id
        saveTurnState(turnState, for: campaignName)
        let currentView = view(from: currentPlayer)
        if campaignName == currentCampaignName {
            do {
                try await persistConfiguredCampaignEncounter(currentTurnID: currentView.id)
            } catch {
                print("Failed to persist encounter state:", error)
            }
        }
        return GameState(
            round: turnState.roundIndex,
            encounterState: encounterState,
            currentTurnId: currentView.id,
            currentTurnName: currentView.name,
            players: players
        )
    }

    func nextTurn(
        campaignName: String,
        encounterState: EncounterState,
        expectedRound: Int,
        expectedCurrentTurnID: UUID
    ) async throws -> TurnStateUpdate {
        currentEncounterState = encounterState
        let turnCandidates = visibleTurnCandidates(campaignName: campaignName)
        var turnState = turnState(for: campaignName)
        alignTurnStateToCurrentTurnID(turnState: &turnState, candidates: turnCandidates)

        guard turnState.roundIndex == expectedRound,
              turnState.currentTurnID == expectedCurrentTurnID else {
            throw Abort(.conflict, reason: "The active turn has already changed. Refresh and try again.")
        }

        if turnCandidates.isEmpty {
            turnState.roundIndex = 1
            turnState.turnIndex = 0
            turnState.currentTurnID = nil
            saveTurnState(turnState, for: campaignName)
            return TurnStateUpdate(round: turnState.roundIndex, currentTurnId: nil, revealedCharacter: nil)
        }

        if turnState.turnIndex + 1 >= turnCandidates.count {
            turnState.roundIndex += 1
            turnState.turnIndex = 0
        } else {
            turnState.turnIndex += 1
        }

        if encounterState == .active,
           !advanceTurnStatePastAutoSkip(&turnState, candidates: turnCandidates) {
            turnState.currentTurnID = nil
            saveTurnState(turnState, for: campaignName)
            return TurnStateUpdate(round: turnState.roundIndex, currentTurnId: nil, revealedCharacter: nil)
        }

        guard turnState.turnIndex < turnCandidates.count else {
            return TurnStateUpdate(round: turnState.roundIndex, currentTurnId: nil, revealedCharacter: nil)
        }
        let currentPlayer = turnCandidates[turnState.turnIndex]
        var revealedCharacter: PlayerView?
        if currentPlayer.isHidden && currentPlayer.revealOnTurn {
            var updated = currentPlayer
            updated.isHidden = false
            updated.revealOnTurn = false
            storeCharacter(updated)
            revealedCharacter = view(from: updated)
        }

        turnState.currentTurnID = currentPlayer.id
        saveTurnState(turnState, for: campaignName)
        let currentView = view(from: revealedCharacter == nil ? currentPlayer : (storage[currentPlayer.id]?.character ?? currentPlayer))
        if campaignName == currentCampaignName {
            do {
                try await persistConfiguredCampaignEncounter(currentTurnID: currentView.id)
            } catch {
                print("Failed to persist next turn state:", error)
            }
        }
        return TurnStateUpdate(
            round: turnState.roundIndex,
            currentTurnId: currentView.id,
            revealedCharacter: revealedCharacter
        )
    }
}

extension Application {
    var userStore: UserStore {
        if let userStore = storage[UserStoreKey.self] {
            return userStore
        }
        let userStore = UserStore()
        storage[UserStoreKey.self] = userStore
        return userStore
    }
}
