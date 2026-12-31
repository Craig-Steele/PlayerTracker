import FluentSQLiteDriver
import Vapor
import Testing
import SQLKit
@testable import PlayerTracker

@Suite("Database Migrations")
struct DatabaseMigrationsTests {
    @Test("database shape verification rejects legacy campaign player session schema")
    func databaseShapeVerificationRejectsLegacyCampaignPlayerSessionSchema() async throws {
        let app = try await makeApp(withLegacyPlayerSessionSchema: true)
        defer { shutdownApplicationSynchronously(app) }

        do {
            try await DatabaseMigrations.verifyShape(on: app.db)
            Issue.record("Expected legacy database schema verification to fail.")
        } catch {
            let abort = error as? AbortError
            #expect(abort?.status == .internalServerError)
        }
    }

    @Test("legacy player session schema migration creates players table")
    func legacyPlayerSessionSchemaMigrationCreatesPlayersTable() async throws {
        let app = try await makeApp(withLegacyPlayerSessionSchema: true)
        defer { shutdownApplicationSynchronously(app) }

        try await CreatePlayers().prepare(on: app.db)
        try await MigrateLegacyCampaignPlayerSessionsToPlayers().prepare(on: app.db)
        try await AddInviteOnlyToCampaigns().prepare(on: app.db)
        try await AddCharacterClaimColumnsToCharacters().prepare(on: app.db)
        try await AddCharacterClaimableToCharacters().prepare(on: app.db)
        try await AddLastPlayedByNameToCharacters().prepare(on: app.db)
        try await AddReferenceUrlToCharacters().prepare(on: app.db)
        try await AddStatBlockIdToCharacters().prepare(on: app.db)
        try await AddCurrencyToCharacters().prepare(on: app.db)
        try await AddInventoryToCharacters().prepare(on: app.db)
        try await AddUserDataFilesToCampaigns().prepare(on: app.db)
        try await AddPartyTreasureToCampaigns().prepare(on: app.db)
        try await AddCurrencyToCampaigns().prepare(on: app.db)
        try await AddLastSelectedAtToCampaigns().prepare(on: app.db)
        try await CreateCampaignInvites().prepare(on: app.db)
        try await DatabaseMigrations.verifyShape(on: app.db)
    }

    @Test("legacy character schema migration adds last played by name column")
    func legacyCharacterSchemaMigrationAddsLastPlayedByNameColumn() async throws {
        let app = try await makeApp(withLegacyPlayerSessionSchema: true)
        defer { shutdownApplicationSynchronously(app) }

        try await CreatePlayers().prepare(on: app.db)
        try await MigrateLegacyCampaignPlayerSessionsToPlayers().prepare(on: app.db)
        try await AddInviteOnlyToCampaigns().prepare(on: app.db)
        try await AddCharacterClaimColumnsToCharacters().prepare(on: app.db)
        try await AddCharacterClaimableToCharacters().prepare(on: app.db)
        try await AddLastPlayedByNameToCharacters().prepare(on: app.db)
        try await AddReferenceUrlToCharacters().prepare(on: app.db)
        try await AddStatBlockIdToCharacters().prepare(on: app.db)
        try await AddCurrencyToCharacters().prepare(on: app.db)
        try await AddInventoryToCharacters().prepare(on: app.db)
        try await AddUserDataFilesToCampaigns().prepare(on: app.db)
        try await AddPartyTreasureToCampaigns().prepare(on: app.db)
        try await AddCurrencyToCampaigns().prepare(on: app.db)
        try await AddLastSelectedAtToCampaigns().prepare(on: app.db)
        try await CreateCampaignInvites().prepare(on: app.db)
        try await DatabaseMigrations.verifyShape(on: app.db)
    }

    @Test("database shape verification rejects legacy campaign timeout schema")
    func databaseShapeVerificationRejectsLegacyCampaignTimeoutSchema() async throws {
        let app = try await makeApp(withLegacyCampaignSchema: true)
        defer { shutdownApplicationSynchronously(app) }

        try await CreatePlayers().prepare(on: app.db)
        try await MigrateLegacyCampaignPlayerSessionsToPlayers().prepare(on: app.db)
        try await AddCharacterClaimColumnsToCharacters().prepare(on: app.db)
        try await AddCharacterClaimableToCharacters().prepare(on: app.db)

        do {
            try await DatabaseMigrations.verifyShape(on: app.db)
            Issue.record("Expected legacy campaign timeout schema verification to fail.")
        } catch {
            let abort = error as? AbortError
            #expect(abort?.status == .internalServerError)
        }
    }

    @Test("legacy campaign schema migration adds invite table")
    func legacyCampaignSchemaMigrationAddsInviteTable() async throws {
        let app = try await makeApp(withLegacyCampaignSchema: true)
        defer { shutdownApplicationSynchronously(app) }

        try await CreatePlayers().prepare(on: app.db)
        try await MigrateLegacyCampaignPlayerSessionsToPlayers().prepare(on: app.db)
        try await AddCharacterClaimColumnsToCharacters().prepare(on: app.db)
        try await AddCharacterClaimableToCharacters().prepare(on: app.db)
        try await AddClaimTimeoutMinutesToCampaigns().prepare(on: app.db)
        try await AddInviteOnlyToCampaigns().prepare(on: app.db)
        try await AddReferenceUrlToCharacters().prepare(on: app.db)
        try await AddStatBlockIdToCharacters().prepare(on: app.db)
        try await AddCurrencyToCharacters().prepare(on: app.db)
        try await AddInventoryToCharacters().prepare(on: app.db)
        try await AddUserDataFilesToCampaigns().prepare(on: app.db)
        try await AddPartyTreasureToCampaigns().prepare(on: app.db)
        try await AddCurrencyToCampaigns().prepare(on: app.db)
        try await AddLastSelectedAtToCampaigns().prepare(on: app.db)
        try await CreateCampaignInvites().prepare(on: app.db)
        try await DatabaseMigrations.verifyShape(on: app.db)
    }

    private func makeApp(
        withLegacyPlayerSessionSchema: Bool = false,
        withLegacyCampaignSchema: Bool = false
    ) async throws -> Application {
        let app = try await Application.make(.testing)
        quietTestLogging(for: app)
        let databaseFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("roll4initiative-migration-\(UUID().uuidString).sqlite3")

        app.databases.use(.sqlite(.file(databaseFileURL.path)), as: .sqlite)
        try await createLegacyDatabase(
            on: app.db,
            legacyPlayerSessionSchema: withLegacyPlayerSessionSchema,
            legacyCampaignSchema: withLegacyCampaignSchema
        )

        return app
    }

    private func createLegacyDatabase(
        on database: any Database,
        legacyPlayerSessionSchema: Bool,
        legacyCampaignSchema: Bool
    ) async throws {
        guard let sqlDatabase = database as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Expected a SQL database for migration tests.")
        }

        let playerSessionColumns = legacyPlayerSessionSchema
            ? """
              CREATE TABLE IF NOT EXISTS campaign_player_sessions (
                  id UUID PRIMARY KEY,
                  campaign_id UUID NOT NULL,
                  display_name TEXT NOT NULL,
                  display_name_normalized TEXT NOT NULL,
                  token_hash TEXT NOT NULL,
                  expires_at REAL NOT NULL,
                  revoked_at REAL,
                  created_at REAL,
                  updated_at REAL,
                  CONSTRAINT "uq:campaign_player_sessions.campaign_id+campaign_player_sessions.display_name_normalized" UNIQUE ("campaign_id", "display_name_normalized"),
                  CONSTRAINT "uq:campaign_player_sessions.token_hash" UNIQUE ("token_hash")
              );
              """
            : """
              CREATE TABLE IF NOT EXISTS campaign_player_sessions (
                  id UUID PRIMARY KEY,
                  campaign_id UUID NOT NULL,
                  display_name TEXT NOT NULL,
                  display_name_normalized TEXT NOT NULL,
                  previous_display_names_json TEXT,
                  token_hash TEXT NOT NULL,
                  expires_at REAL NOT NULL,
                  revoked_at REAL,
                  created_at REAL,
                  updated_at REAL,
                  CONSTRAINT "uq:campaign_player_sessions.campaign_id+campaign_player_sessions.display_name_normalized" UNIQUE ("campaign_id", "display_name_normalized"),
                  CONSTRAINT "uq:campaign_player_sessions.token_hash" UNIQUE ("token_hash")
              );
              """

        let campaignColumns = legacyCampaignSchema
            ? """
              CREATE TABLE IF NOT EXISTS campaigns (
                  id UUID PRIMARY KEY,
                  name TEXT NOT NULL,
                  ruleset_id TEXT NOT NULL,
                  is_archived BOOL NOT NULL,
                  created_at REAL,
                  updated_at REAL
              );
              """
            : """
              CREATE TABLE IF NOT EXISTS campaigns (
                  id UUID PRIMARY KEY,
                  name TEXT NOT NULL,
                  ruleset_id TEXT NOT NULL,
                  is_archived BOOL NOT NULL,
                  claim_timeout_minutes INT,
                  created_at REAL,
                  updated_at REAL
              );
              """

        let characterColumns = """
        CREATE TABLE IF NOT EXISTS characters (
            id UUID PRIMARY KEY,
            campaign_id UUID NOT NULL,
            owner_id UUID NOT NULL,
            owner_name TEXT NOT NULL,
            name TEXT NOT NULL,
            initiative REAL,
            reveal_stats BOOL NOT NULL,
            auto_skip_turn BOOL NOT NULL,
            use_app_initiative_roll BOOL NOT NULL,
            initiative_bonus INT NOT NULL,
            is_hidden BOOL NOT NULL,
            reveal_on_turn BOOL NOT NULL,
            created_at REAL,
            updated_at REAL
        )
        """

        try await sqlDatabase.raw(SQLQueryString(campaignColumns)).run()
        try await sqlDatabase.raw(SQLQueryString(playerSessionColumns)).run()
        try await sqlDatabase.raw(SQLQueryString(characterColumns)).run()
    }
}
