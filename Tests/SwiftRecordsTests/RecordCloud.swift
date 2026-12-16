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
    typealias Token = Int
    typealias Tag = CKRecord.SystemFields
    typealias Snapshot = Database<RecordCloud>.Snapshot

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
        let snapshots = try store.records.withLock { records in
            try records.values.compactMap { record -> Snapshot? in
                guard let id = CKRecordServer.identifier(for: record.recordID, in: session) else { return nil }
                return try CKRecordDecoder().decode(record, as: id, schema: schemas.schema(for: record.recordType))
            }
        }
        try session.transaction { batch in
            for snapshot in snapshots { batch.merge(snapshot: snapshot) }
        }
    }

    func sendChanges(from session: Database<RecordCloud>.Session) async throws {
        var accepted: [Snapshot] = []
        for snapshot in try session.pending() where snapshot.json != nil {
            let sent = try CKRecordEncoder().encode(snapshot, in: CKRecordServer.zoneID(for: snapshot.id.zone), schema: session.schemas.schema(for: snapshot.id.type))
            let name = sent.recordID.recordName
            // When it was modified changes with every send, so only the value's own keys are kept.
            store.sentKeys.withLock { $0[name] = Set(sent.changedKeys()).subtracting([CKRecord.modifiedField]) }
            let tag = store.records.withLock { records in
                guard let saved = records[name] else {
                    records[name] = sent
                    return sent.systemFields
                }
                for key in sent.changedKeys() { saved[key] = sent[key] }
                return saved.systemFields
            }
            accepted.append(Snapshot(id: snapshot.id, json: snapshot.json, tag: tag, modified: snapshot.modified))
        }
        try session.transaction { batch in
            for snapshot in accepted { batch.rebase(snapshot: snapshot) }
        }
    }

    /// The snapshot this device's database stores for `id`, with its `patch`, or `nil` when there is none or it is a
    /// local removal, read through the public session as any server reads its type's rows.
    func stored(_ id: Snapshot.ID) throws -> Snapshot? {
        try session.withLock { $0 }?.fetch(id.type, in: id.zone).first { $0.id == id }
    }

    /// The keys the record `name` last sent.
    func sentKeys(_ name: String) -> Set<String>? {
        store.sentKeys.withLock { $0[name] }
    }
}
