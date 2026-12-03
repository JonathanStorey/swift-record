import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Synchronization

/// A server that keeps records in memory, sent through `CKRecordEncoder` and fetched through `CKRecordDecoder`, so a
/// value travels through a `CKRecord` on its way between databases.
///
/// Like CloudKit, it saves only the keys a record changed onto the record it holds, and a value is confirmed as it was
/// sent, as `CKRecordServer` confirms it. Each device's database has its own `RecordCloud`, and they share a `Store`.
final class RecordCloud: SyncableServer {
    typealias Zone = String?
    typealias Token = Int
    typealias Row = Database<RecordCloud>.Row

    /// What the cloud holds, shared by every device.
    final class Store: Sendable {
        /// Every record, by name.
        let records = Mutex<[String: CKRecord]>([:])
        /// The keys each record last sent, by name.
        let sentKeys = Mutex<[String: Set<String>]>([:])
    }

    let store: Store
    /// The session of this device's database, once it started the server.
    let session = Mutex<Database<RecordCloud>.Session?>(nil)

    init(store: Store = Store()) {
        self.store = store
    }

    func start(session: Database<RecordCloud>.Session) async throws {
        self.session.withLock { $0 = session }
    }

    func fetchChanges(into session: Database<RecordCloud>.Session) async throws {
        let schemas = session.schemas
        let rows = try store.records.withLock { records in
            try records.values.map { try CKRecordDecoder().decode(Row.self, from: $0, in: nil, schema: schemas.schema(for: $0.recordType)) }
        }
        try session.transaction { batch in
            for row in rows { batch.merge(row: row) }
        }
    }

    func sendChanges(from session: Database<RecordCloud>.Session) async throws {
        var accepted: [Row] = []
        for row in try session.pending() where row.json != nil {
            let sent = try CKRecordEncoder().encode(row, schema: session.schemas.schema(for: row.id.type))
            let name = sent.recordID.recordName
            store.sentKeys.withLock { $0[name] = Set(sent.changedKeys()) }
            let tag = store.records.withLock { records in
                guard let saved = records[name] else {
                    records[name] = sent
                    return sent.systemFields.data
                }
                for key in sent.changedKeys() { saved[key] = sent[key] }
                return saved.systemFields.data
            }
            accepted.append(Row(id: row.id, json: row.json, tag: tag))
        }
        try session.transaction { batch in
            for row in accepted { batch.rebase(row: row) }
        }
    }

    /// The row this device's database stores for `id`, with its `revert`.
    func stored(_ id: Row.ID) throws -> Row? {
        try session.withLock { $0 }?.fetch(id: id)
    }

    /// The keys the record `name` last sent.
    func sentKeys(_ name: String) -> Set<String>? {
        store.sentKeys.withLock { $0[name] }
    }
}
