import CloudKit
import Foundation

// The server talks to CloudKit's sync engines only through these, so a test can stand in for iCloud and play every
// event a real engine delivers. `CKContainer` and `CKSyncEngine` conform as they are, and one initializer turns a
// `CKSyncEngine.Event`, which no test can build, into the server's own `Event`.

extension CKRecordServer {
    /// What the server asks of iCloud: the account's status and an engine for each database.
    protocol Service: Sendable {
        /// The status of the device's iCloud account.
        func accountStatus() async throws -> CKAccountStatus

        /// An engine for the database of `scope`, starting from `state`, which an earlier engine's `.stateUpdate`
        /// saved, or from nothing, and handing its events to `delegate`.
        func makeEngine(for scope: CKDatabase.Scope, from state: Data?, delegate: Delegate) -> any SyncEngine
    }

    /// What the server asks of a sync engine: the changes it holds to send, and a fetch or a send on demand.
    protocol SyncEngine: AnyObject, Sendable {
        /// The scope of the engine's database: `.private` or `.shared`.
        var scope: CKDatabase.Scope { get }

        var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { get }
        func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange])
        func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange])

        var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { get }
        func add(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange])
        func remove(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange])

        /// Fetches what changed on the server, delivering each change as an event.
        func fetch() async throws
        /// Sends the pending changes, asking the delegate for each batch, and delivers the results as events.
        func send() async throws
    }

    /// One event of a sync engine, as the server handles it, holding only what the server reads.
    enum Event: @unchecked Sendable {
        /// The engine's state, encoded, to save as the database's token.
        case stateUpdate(Data)
        case accountChange(CKSyncEngine.Event.AccountChange.ChangeType)
        case fetchedDatabaseChanges(modified: [CKRecordZone.ID], deleted: [(zoneID: CKRecordZone.ID, reason: CKDatabase.DatabaseChange.Deletion.Reason)])
        case fetchedRecordZoneChanges(modified: [CKRecord], deleted: [CKRecord.ID])
        case sentDatabaseChanges(saved: [CKRecordZone.ID], failed: [(zoneID: CKRecordZone.ID, error: CKError)])
        case sentRecordZoneChanges(saved: [CKRecord], failedSaves: [(record: CKRecord, error: CKError)], deleted: [CKRecord.ID], failedDeletes: [CKRecord.ID: CKError])
        case willFetchChanges
        case didFetchRecordZoneChanges(error: CKError?)
        case didFetchChanges
        case willSendChanges
        case didSendChanges
    }
}

extension CKRecordServer.Event {
    /// The server's form of `event`, or `nil` for one the server ignores.
    init?(_ event: CKSyncEngine.Event) {
        switch event {
        case .stateUpdate(let update):
            guard let state = try? JSONEncoder().encode(update.stateSerialization) else { return nil }
            self = .stateUpdate(state)
        case .accountChange(let change):
            self = .accountChange(change.changeType)
        case .fetchedDatabaseChanges(let changes):
            self = .fetchedDatabaseChanges(modified: changes.modifications.map(\.zoneID), deleted: changes.deletions.map { ($0.zoneID, $0.reason) })
        case .fetchedRecordZoneChanges(let changes):
            self = .fetchedRecordZoneChanges(modified: changes.modifications.map(\.record), deleted: changes.deletions.map(\.recordID))
        case .sentDatabaseChanges(let changes):
            self = .sentDatabaseChanges(saved: changes.savedZones.map(\.zoneID), failed: changes.failedZoneSaves.map { ($0.zone.zoneID, $0.error) })
        case .sentRecordZoneChanges(let changes):
            self = .sentRecordZoneChanges(saved: changes.savedRecords, failedSaves: changes.failedRecordSaves.map { ($0.record, $0.error) },
                                          deleted: changes.deletedRecordIDs, failedDeletes: changes.failedRecordDeletes)
        case .willFetchChanges:
            self = .willFetchChanges
        case .didFetchRecordZoneChanges(let fetched):
            self = .didFetchRecordZoneChanges(error: fetched.error)
        case .didFetchChanges:
            self = .didFetchChanges
        case .willSendChanges:
            self = .willSendChanges
        case .didSendChanges:
            self = .didSendChanges
        default:
            return nil
        }
    }
}

extension CKContainer: CKRecordServer.Service {
    func makeEngine(for scope: CKDatabase.Scope, from state: Data?, delegate: CKRecordServer.Delegate) -> any CKRecordServer.SyncEngine {
        let database: CKDatabase = scope == .shared ? sharedCloudDatabase : privateCloudDatabase
        let serialization = state.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        return CKSyncEngine(CKSyncEngine.Configuration(database: database, stateSerialization: serialization, delegate: delegate))
    }
}

extension CKSyncEngine: CKRecordServer.SyncEngine {
    var scope: CKDatabase.Scope { database.databaseScope }

    var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { state.pendingRecordZoneChanges }

    func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        state.add(pendingRecordZoneChanges: changes)
    }

    func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        state.remove(pendingRecordZoneChanges: changes)
    }

    var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { state.pendingDatabaseChanges }

    func add(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
        state.add(pendingDatabaseChanges: changes)
    }

    func remove(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
        state.remove(pendingDatabaseChanges: changes)
    }

    func fetch() async throws {
        try await fetchChanges()
    }

    func send() async throws {
        try await sendChanges()
    }
}
