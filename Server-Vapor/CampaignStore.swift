import Foundation
import Fluent
import Vapor

actor CampaignStore {
    private var currentName: String
    private var currentRulesetId: String
    private var currentLibrary: RuleSetLibrary
    private var currentEncounterState: EncounterState
    private var currentClaimTimeoutMinutes: Int
    private var currentIsInviteOnly: Bool
    private var currentUserdataFiles: [String]
    private var currentUserdataLibraries: [CampaignUserDataFile]
    private var currentEnabledRulesetIds: [String]
    private var currentPartyTreasure: [InventoryEntry]
    private var currentCurrency: [CurrencyAmount]
    private var currentSelectedMapID: String?
    private var currentCampaignID: UUID?
    private var database: (any Database)?
    private var partyTreasureMutationIsActive = false
    private var partyTreasureMutationWaiters: [CheckedContinuation<Void, Never>] = []
    private let restorePersistedState: Bool
    private let persistChanges: Bool

    init(
        defaultLibrary: RuleSetLibrary,
        defaultName: String = "Campaign",
        restorePersistedState: Bool = true,
        persistChanges: Bool = true
    ) {
        self.restorePersistedState = restorePersistedState
        self.persistChanges = persistChanges
        self.currentName = defaultName
        self.currentRulesetId = defaultLibrary.id
        self.currentLibrary = defaultLibrary
        self.currentEncounterState = .new
        self.currentClaimTimeoutMinutes = 5
        self.currentIsInviteOnly = false
        self.currentUserdataFiles = []
        self.currentUserdataLibraries = []
        self.currentEnabledRulesetIds = [defaultLibrary.id]
        self.currentPartyTreasure = []
        self.currentCurrency = []
        self.currentSelectedMapID = nil
        self.currentCampaignID = nil
    }

    func configure(database: any Database) async throws {
        self.database = database
        if restorePersistedState,
           let loaded = try await DatabasePersistence.loadMostRecentlySelectedCampaign(on: database) {
            try await restoreCampaignState(loaded)
        }
    }

    func state() -> CampaignState? {
        guard let currentCampaignID else {
            return nil
        }
        return CampaignState(
            id: currentCampaignID,
            name: currentName,
            rulesetId: currentRulesetId,
            rulesetLabel: currentLibrary.label,
            encounterState: currentEncounterState,
            claimTimeoutMinutes: currentClaimTimeoutMinutes,
            isInviteOnly: currentIsInviteOnly,
            userdataFiles: currentUserdataFiles,
            enabledRulesetIds: currentEnabledRulesetIds,
            partyTreasure: currentPartyTreasure,
            currency: currentCurrency,
            selectedMapID: currentSelectedMapID
        )
    }

    func library() -> RuleSetLibrary {
        currentLibrary
    }

    func currentCampaignName() -> String {
        currentName
    }

    func activeCampaignID() -> UUID? {
        currentCampaignID
    }

    func encounterState() -> EncounterState {
        currentEncounterState
    }

    func selectMap(_ mapID: String?) async throws -> CampaignState {
        guard let database, let currentCampaignID else {
            throw Abort(.internalServerError, reason: "Database is not configured.")
        }
        currentSelectedMapID = mapID
        try await DatabasePersistence.updateCampaignSelectedMap(
            campaignID: currentCampaignID,
            mapID: mapID,
            on: database
        )
        return state()!
    }

    func activeCampaign() -> CampaignState? {
        state()
    }

    func campaigns() async throws -> [CampaignSummary] {
        guard let database else { return [] }
        let campaigns = try await DatabasePersistence.loadCampaigns(on: database)
        return campaigns.map {
            CampaignSummary(
                id: $0.id,
                name: $0.name,
                rulesetId: $0.rulesetId,
                rulesetLabel: (try? RuleSetLibraryLoader.loadLibrary(id: $0.rulesetId).label) ?? $0.rulesetId,
                encounterState: $0.encounterState,
                isActive: $0.id == currentCampaignID,
                claimTimeoutMinutes: $0.claimTimeoutMinutes,
                isInviteOnly: $0.isInviteOnly
            )
        }
    }

    func createCampaign(
        name: String,
        rulesetId: String,
        claimTimeoutMinutes: Int? = nil,
        isInviteOnly: Bool = false
    ) async throws -> CampaignSummary {
        guard let database else {
            throw Abort(.internalServerError, reason: "Database is not configured.")
        }
        let campaignID = try await DatabasePersistence.createCampaignMetadata(
            name: name,
            rulesetId: rulesetId,
            claimTimeoutMinutes: claimTimeoutMinutes ?? currentClaimTimeoutMinutes,
            isInviteOnly: isInviteOnly,
            on: database
        )
        guard let created = try await DatabasePersistence.loadCampaign(id: campaignID, on: database) else {
            throw Abort(.internalServerError, reason: "Failed to load created campaign.")
        }
        return CampaignSummary(
            id: created.id,
            name: created.name,
            rulesetId: created.rulesetId,
            rulesetLabel: (try? RuleSetLibraryLoader.loadLibrary(id: created.rulesetId).label) ?? created.rulesetId,
            encounterState: created.encounterState,
            isActive: created.id == currentCampaignID,
            claimTimeoutMinutes: created.claimTimeoutMinutes,
            isInviteOnly: created.isInviteOnly
        )
    }

    func updateCampaign(
        id campaignID: UUID,
        name: String,
        rulesetId: String,
        claimTimeoutMinutes: Int? = nil,
        isInviteOnly: Bool? = nil
    ) async throws -> CampaignSummary {
        guard let database else {
            throw Abort(.internalServerError, reason: "Database is not configured.")
        }
        guard let loaded = try await DatabasePersistence.loadCampaign(id: campaignID, on: database) else {
            throw Abort(.notFound, reason: "Campaign not found.")
        }
        guard loaded.rulesetId == rulesetId else {
            throw Abort(.conflict, reason: "Campaign ruleset cannot be changed after creation.")
        }
        let updatedID = try await DatabasePersistence.updateCampaignMetadata(
            id: campaignID,
            name: name,
            rulesetId: loaded.rulesetId,
            claimTimeoutMinutes: claimTimeoutMinutes,
            isInviteOnly: isInviteOnly,
            on: database
        )
        guard let updated = try await DatabasePersistence.loadCampaign(id: updatedID, on: database) else {
            throw Abort(.internalServerError, reason: "Failed to load updated campaign.")
        }
        if currentCampaignID == updatedID {
            currentName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            currentRulesetId = rulesetId
            currentLibrary = try RuleSetLibraryLoader.loadLibrary(id: rulesetId)
            currentClaimTimeoutMinutes = updated.claimTimeoutMinutes
            currentIsInviteOnly = updated.isInviteOnly
            currentUserdataFiles = updated.userdataFiles
            currentUserdataLibraries = updated.userdataLibraries
            currentEnabledRulesetIds = updated.enabledRulesetIds
            currentPartyTreasure = updated.partyTreasure
            currentCurrency = updated.currency
            currentSelectedMapID = updated.selectedMapID
        }
        return CampaignSummary(
            id: updated.id,
            name: updated.name,
            rulesetId: updated.rulesetId,
            rulesetLabel: (try? RuleSetLibraryLoader.loadLibrary(id: updated.rulesetId).label) ?? updated.rulesetId,
            encounterState: updated.encounterState,
            isActive: updated.id == currentCampaignID,
            claimTimeoutMinutes: updated.claimTimeoutMinutes,
            isInviteOnly: updated.isInviteOnly
        )
    }

    func setEncounterState(_ state: EncounterState) async {
        currentEncounterState = state
        await savePersistedStateIfNeeded()
    }

    func selectCampaign(id campaignID: UUID) async throws -> CampaignState {
        try await withPartyTreasureMutation {
            guard let database else {
                throw Abort(.internalServerError, reason: "Database is not configured.")
            }
            guard let loaded = try await DatabasePersistence.loadCampaign(id: campaignID, on: database) else {
                throw Abort(.notFound, reason: "Campaign not found.")
            }

            currentCampaignID = loaded.id
            currentName = loaded.name
            currentRulesetId = loaded.rulesetId
            currentLibrary = try RuleSetLibraryLoader.loadLibrary(id: loaded.rulesetId)
            currentEncounterState = loaded.encounterState
            currentClaimTimeoutMinutes = loaded.claimTimeoutMinutes
            currentIsInviteOnly = loaded.isInviteOnly
            currentUserdataFiles = loaded.userdataFiles
            currentUserdataLibraries = loaded.userdataLibraries
            currentEnabledRulesetIds = loaded.enabledRulesetIds
            currentPartyTreasure = loaded.partyTreasure
            currentCurrency = loaded.currency
            currentSelectedMapID = loaded.selectedMapID
            try await DatabasePersistence.markCampaignSelected(campaignID: campaignID, on: database)
            return state()!
        }
    }

    func update(
        name: String,
        rulesetId: String,
        claimTimeoutMinutes: Int? = nil,
        isInviteOnly: Bool? = nil
    ) async throws -> CampaignState {
        try await withPartyTreasureMutation {
            if restorePersistedState,
               let database,
               let loaded = try await DatabasePersistence.loadCampaign(named: name, on: database) {
                let updatedID = try await DatabasePersistence.updateCampaignMetadata(
                    id: loaded.id,
                    name: name,
                    rulesetId: rulesetId,
                    claimTimeoutMinutes: claimTimeoutMinutes ?? loaded.claimTimeoutMinutes,
                    isInviteOnly: isInviteOnly ?? loaded.isInviteOnly,
                    on: database
                )
                guard let updated = try await DatabasePersistence.loadCampaign(id: updatedID, on: database) else {
                    throw Abort(.internalServerError, reason: "Failed to load updated campaign.")
                }
                currentCampaignID = updated.id
                currentName = updated.name
                currentRulesetId = updated.rulesetId
                currentLibrary = try RuleSetLibraryLoader.loadLibrary(id: updated.rulesetId)
                currentEncounterState = updated.encounterState
                currentClaimTimeoutMinutes = updated.claimTimeoutMinutes
                currentIsInviteOnly = updated.isInviteOnly
                currentUserdataFiles = updated.userdataFiles
                currentUserdataLibraries = updated.userdataLibraries
                currentEnabledRulesetIds = updated.enabledRulesetIds
                currentPartyTreasure = updated.partyTreasure
                currentCurrency = updated.currency
                currentSelectedMapID = updated.selectedMapID
                try await DatabasePersistence.markCampaignSelected(campaignID: updatedID, on: database)
                return state()!
            }

            let library = try RuleSetLibraryLoader.loadLibrary(id: rulesetId)
            currentName = name
            currentRulesetId = library.id
            currentLibrary = library
            currentEncounterState = .new
            currentClaimTimeoutMinutes = max(-1, claimTimeoutMinutes ?? 5)
            currentIsInviteOnly = isInviteOnly ?? false
            currentUserdataFiles = []
            currentUserdataLibraries = []
            currentEnabledRulesetIds = [library.id]
            currentPartyTreasure = []
            currentCurrency = []
            currentSelectedMapID = nil
            await savePersistedStateIfNeeded()
            return state()!
        }
    }

    private func savePersistedStateIfNeeded() async {
        guard persistChanges, let database else { return }
        do {
            currentCampaignID = try await DatabasePersistence.upsertCampaignMetadata(
                name: currentName,
                rulesetId: currentRulesetId,
                claimTimeoutMinutes: currentClaimTimeoutMinutes,
                isInviteOnly: currentIsInviteOnly,
                on: database
            )
            if let currentCampaignID {
                try await DatabasePersistence.updateCampaignUserDataLibraries(
                    campaignID: currentCampaignID,
                    files: currentUserdataLibraries,
                    enabledRulesetIds: currentEnabledRulesetIds,
                    on: database
                )
                try await DatabasePersistence.updateCampaignPartyTreasure(
                    campaignID: currentCampaignID,
                    items: currentPartyTreasure,
                    currency: currentCurrency,
                    on: database
                )
                try await DatabasePersistence.updateCampaignSelectedMap(
                    campaignID: currentCampaignID,
                    mapID: currentSelectedMapID,
                    on: database
                )
                try await DatabasePersistence.markCampaignSelected(campaignID: currentCampaignID, on: database)
            }
        } catch {
            print("Failed to persist campaign metadata:", error)
        }
    }

    private func restoreCampaignState(_ loaded: CampaignPersistenceState) async throws {
        currentName = loaded.name
        currentRulesetId = loaded.rulesetId
        currentLibrary = try RuleSetLibraryLoader.loadLibrary(id: loaded.rulesetId)
        currentEncounterState = loaded.encounterState
        currentClaimTimeoutMinutes = loaded.claimTimeoutMinutes
        currentIsInviteOnly = loaded.isInviteOnly
        currentUserdataFiles = loaded.userdataFiles
        currentUserdataLibraries = loaded.userdataLibraries
        currentEnabledRulesetIds = loaded.enabledRulesetIds
        currentPartyTreasure = loaded.partyTreasure
        currentCurrency = loaded.currency
        currentSelectedMapID = loaded.selectedMapID
        currentCampaignID = loaded.id
    }

    func updateUserdataFiles(_ files: [String]) async throws -> CampaignState {
        guard let database, let currentCampaignID else {
            throw Abort(.internalServerError, reason: "Database is not configured.")
        }
        currentUserdataFiles = normalizeUserdataFiles(files)
        currentUserdataLibraries = currentUserdataFiles.map {
            CampaignUserDataFile(name: $0, rulesetId: currentRulesetId, kind: "creatures")
        } + currentUserdataLibraries.filter { $0.rulesetId != currentRulesetId }
        try await DatabasePersistence.updateCampaignUserDataFiles(
            campaignID: currentCampaignID,
            files: currentUserdataFiles,
            on: database
        )
        return state()!
    }

    func userdataLibraries() -> [CampaignUserDataFile] {
        currentUserdataLibraries
    }

    func enabledRulesetIds() -> [String] {
        currentEnabledRulesetIds
    }

    func updateUserdataLibraries(_ files: [CampaignUserDataFile], enabledRulesetIds: [String]) async throws -> CampaignState {
        guard let database, let currentCampaignID else {
            throw Abort(.internalServerError, reason: "Database is not configured.")
        }
        currentUserdataLibraries = files
        currentEnabledRulesetIds = Array(Set(enabledRulesetIds + [currentRulesetId])).sorted()
        currentUserdataFiles = files.filter { $0.rulesetId == currentRulesetId }.map(\.name)
        try await DatabasePersistence.updateCampaignUserDataLibraries(
            campaignID: currentCampaignID,
            files: currentUserdataLibraries,
            enabledRulesetIds: currentEnabledRulesetIds,
            on: database
        )
        return state()!
    }

    func availableUserdataFiles() -> [String] {
        currentUserdataFiles
    }

    func partyTreasure() -> [InventoryEntry] {
        currentPartyTreasure
    }

    func currency() -> [CurrencyAmount] {
        currentCurrency
    }

    func updatePartyTreasure(
        _ items: [InventoryEntry],
        currency: [CurrencyAmount]? = nil,
        expectedCampaignID: UUID? = nil
    ) async throws -> CampaignState {
        try await withPartyTreasureMutation {
            guard let database, let currentCampaignID else {
                throw Abort(.internalServerError, reason: "Database is not configured.")
            }
            guard expectedCampaignID == nil || expectedCampaignID == currentCampaignID else {
                throw Abort(.conflict, reason: "Campaign is not active.")
            }
            let normalizedItems = normalizePartyTreasure(items)
            let normalizedCurrency = currency.map(normalizeCurrency)
            try await DatabasePersistence.updateCampaignPartyTreasure(
                campaignID: currentCampaignID,
                items: normalizedItems,
                currency: normalizedCurrency,
                on: database
            )
            currentPartyTreasure = normalizedItems
            if let normalizedCurrency {
                currentCurrency = normalizedCurrency
            }
            return state()!
        }
    }

    func updatePartyTreasure(
        operations: [InventoryListOperation],
        currency: [CurrencyAmount]? = nil,
        expectedCampaignID: UUID? = nil
    ) async throws -> CampaignState {
        try await withPartyTreasureMutation {
            guard let database, let currentCampaignID else {
                throw Abort(.internalServerError, reason: "Database is not configured.")
            }
            guard expectedCampaignID == nil || expectedCampaignID == currentCampaignID else {
                throw Abort(.conflict, reason: "Campaign is not active.")
            }
            let updatedItems = try applyPartyTreasureOperations(operations, to: currentPartyTreasure)
            let normalizedCurrency = currency.map(normalizeCurrency)
            try await DatabasePersistence.updateCampaignPartyTreasure(
                campaignID: currentCampaignID,
                items: updatedItems,
                currency: normalizedCurrency,
                on: database
            )
            currentPartyTreasure = updatedItems
            if let normalizedCurrency {
                currentCurrency = normalizedCurrency
            }
            return state()!
        }
    }

    func claimPartyTreasure(
        itemID: UUID,
        characterID: UUID,
        quantity: Int,
        claimantSessionID: UUID,
        campaignName: String,
        expectedCampaignID: UUID,
        userStore: UserStore
    ) async throws -> (campaign: CampaignState, character: PlayerView) {
        try await withPartyTreasureMutation {
            guard let database, let currentCampaignID,
                  currentCampaignID == expectedCampaignID,
                  currentName == campaignName else {
                throw Abort(.conflict, reason: "Campaign is not active.")
            }
            guard let currentCharacter = await userStore.characterState(for: characterID),
                  currentCharacter.campaignName == campaignName else {
                throw Abort(.notFound, reason: "Character not found.")
            }
            guard currentCharacter.ownerId == claimantSessionID || currentCharacter.claimedSessionId == claimantSessionID else {
                throw Abort(.forbidden, reason: "Claim access required.")
            }
            guard let itemIndex = currentPartyTreasure.firstIndex(where: { $0.id == itemID }) else {
                throw Abort(.notFound, reason: "Party treasure item not found.")
            }
            guard quantity > 0 else {
                throw Abort(.badRequest, reason: "Requested quantity must be greater than zero.")
            }
            let claimedItem = currentPartyTreasure[itemIndex]
            guard quantity <= claimedItem.quantity else {
                throw Abort(.conflict, reason: "Requested quantity exceeds available party treasure.")
            }

            var updatedTreasure = currentPartyTreasure
            let remainingQuantity = claimedItem.quantity - quantity
            if remainingQuantity == 0 {
                updatedTreasure.remove(at: itemIndex)
            } else {
                updatedTreasure[itemIndex] = InventoryEntry(
                    id: claimedItem.id,
                    name: claimedItem.name,
                    quantity: remainingQuantity,
                    value: claimedItem.value,
                    weight: claimedItem.weight,
                    url: claimedItem.url,
                    category: claimedItem.category,
                    containerId: claimedItem.containerId,
                    isContainer: claimedItem.isContainer
                )
            }

            let claimedInventoryItem = InventoryEntry(
                id: UUID(),
                name: claimedItem.name,
                quantity: quantity,
                value: claimedItem.value,
                weight: claimedItem.weight,
                url: claimedItem.url,
                category: claimedItem.category,
                containerId: nil,
                isContainer: false
            )
            var updatedCharacter = currentCharacter
            updatedCharacter.inventory = stackTreasureEntry(into: currentCharacter.inventory, entry: claimedInventoryItem)
            let treasureToPersist = updatedTreasure
            let characterToPersist = updatedCharacter

            let updatedView = try await userStore.performDatabaseActionAndReplaceCharacterState(characterToPersist) {
                try await database.transaction { transaction in
                    try await DatabasePersistence.updateCampaignPartyTreasure(
                        campaignID: currentCampaignID,
                        items: treasureToPersist,
                        on: transaction
                    )
                    try await DatabasePersistence.persistCharacter(
                        characterToPersist,
                        campaignID: currentCampaignID,
                        on: transaction
                    )
                }
            }

            currentPartyTreasure = updatedTreasure
            return (state()!, updatedView)
        }
    }

    private func acquirePartyTreasureMutation() async {
        if !partyTreasureMutationIsActive {
            partyTreasureMutationIsActive = true
            return
        }
        await withCheckedContinuation { continuation in
            partyTreasureMutationWaiters.append(continuation)
        }
        partyTreasureMutationIsActive = true
    }

    private func releasePartyTreasureMutation() {
        precondition(partyTreasureMutationIsActive)
        if partyTreasureMutationWaiters.isEmpty {
            partyTreasureMutationIsActive = false
            return
        }
        partyTreasureMutationWaiters.removeFirst().resume()
    }

    private func withPartyTreasureMutation<T>(_ action: () async throws -> T) async rethrows -> T {
        await acquirePartyTreasureMutation()
        defer { releasePartyTreasureMutation() }
        return try await action()
    }

    private func applyPartyTreasureOperations(
        _ operations: [InventoryListOperation],
        to source: [InventoryEntry]
    ) throws -> [InventoryEntry] {
        var items = source
        for operation in operations {
            switch operation.action {
            case "upsert":
                guard let entry = operation.entry, let itemID = entry.id,
                      operation.itemId == nil || operation.itemId == itemID else {
                    throw Abort(.badRequest, reason: "An upsert operation requires an item entry with a matching id.")
                }
                let normalized = normalizePartyTreasure([entry]).first
                guard let normalized else {
                    throw Abort(.badRequest, reason: "Treasure item name is required.")
                }
                if let index = items.firstIndex(where: { $0.id == itemID }) {
                    items[index] = normalized
                } else {
                    items.append(normalized)
                }
            case "remove":
                guard let itemID = operation.itemId else {
                    throw Abort(.badRequest, reason: "A remove operation requires an item id.")
                }
                items.removeAll { $0.id == itemID }
            default:
                throw Abort(.badRequest, reason: "Inventory operation must be 'upsert' or 'remove'.")
            }
        }
        return items
    }

    private func stackTreasureEntry(into inventory: [InventoryEntry], entry: InventoryEntry) -> [InventoryEntry] {
        let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = normalizedTreasureText(entry.url)
        let category = normalizedTreasureText(entry.category)
        var nextInventory = inventory
        if let index = nextInventory.firstIndex(where: { existing in
            !existing.isContainer && existing.containerId == nil &&
                existing.name.trimmingCharacters(in: .whitespacesAndNewlines) == name &&
                normalizedTreasureText(existing.category) == category &&
                normalizedTreasureText(existing.url) == url &&
                existing.value == entry.value && existing.weight == entry.weight
        }) {
            let existing = nextInventory[index]
            nextInventory[index] = InventoryEntry(
                id: existing.id ?? entry.id,
                name: existing.name,
                quantity: existing.quantity + entry.quantity,
                value: existing.value,
                weight: existing.weight,
                url: existing.url,
                category: existing.category,
                containerId: nil,
                isContainer: false
            )
        } else {
            nextInventory.append(InventoryEntry(
                id: entry.id ?? UUID(),
                name: name,
                quantity: max(1, entry.quantity),
                value: entry.value,
                weight: entry.weight,
                url: url,
                category: category,
                containerId: nil,
                isContainer: false
            ))
        }
        return nextInventory
    }

    private func normalizedTreasureText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func normalizeUserdataFiles(_ files: [String]) -> [String] {
        let normalized = files.compactMap { file -> String? in
            let trimmed = file.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URL(fileURLWithPath: trimmed).lastPathComponent
        }
        return Array(Set(normalized)).sorted { lhs, rhs in
            lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
    }

    private func normalizePartyTreasure(_ items: [InventoryEntry]) -> [InventoryEntry] {
        items.compactMap { item in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let url = item.url?.trimmingCharacters(in: .whitespacesAndNewlines)
            let category = item.category?.trimmingCharacters(in: .whitespacesAndNewlines)
            return InventoryEntry(
                id: item.id,
                name: name,
                quantity: max(1, item.quantity),
                value: item.value,
                weight: item.weight,
                url: url?.isEmpty == false ? url : nil,
                category: category?.isEmpty == false ? category : nil,
                containerId: nil,
                isContainer: false
            )
        }
    }

    private func normalizeCurrency(_ currency: [CurrencyAmount]) -> [CurrencyAmount] {
        var seen = Set<String>()
        return currency.compactMap { amount in
            let unitId = amount.unitId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !unitId.isEmpty, seen.insert(unitId).inserted else { return nil }
            return CurrencyAmount(unitId: unitId, amount: amount.amount)
        }
    }
}
