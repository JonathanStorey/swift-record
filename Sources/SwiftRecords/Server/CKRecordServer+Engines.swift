import CloudKit
import Foundation
import os
import SwiftDatabase
import Synchronization
import Versioning

let logger = Logger(subsystem: "SwiftRecords", category: "CKRecordServer")

extension CKRecordServer {
    typealias Snapshot = Database<CKRecordServer>.Snapshot
    typealias Session = Database<CKRecordServer>.Session

    /// The most changes the engines track ahead of sending.
    ///
    /// The database's pending values are the durable list of what to send, so the engines need only a window of it.
    /// A large first upload then never fills the engines' state, which they read and write whole.
    static let window = 1000

    /// The private and shared databases' engines, kept in step with the database.
    ///
    /// The engines' pending changes are rebuilt from the database's pending values at each start, then kept in step
    /// as the app saves. A change saved before the start, or one the engines lost because their state was not saved
    /// before the app quit, is therefore still sent.
    final class Engines: Sendable {
        let service: any Service
        let session: Session
        let status: Status
        let state = Mutex(State())

        struct State {
            /// Counts each set of engines, so events from replaced engines are ignored.
            var generation = 0
            var delegate: Delegate?
            /// Each engine, keyed like its token: `"private"` or `"shared"`.
            var engines: [String: any SyncEngine] = [:]
            var observer: Database<CKRecordServer>.Observer?
            /// The user's own zones known to exist on the server.
            var zones: Set<CKRecordZone.ID> = []
            /// The JSON of each record as sent, until the server answers for it, since a record holds only the keys that
            /// changed. A record is never sent again while it is here, since the second send would carry the tag the
            /// first replaces, which CloudKit refuses as changed on the server.
            var sending: [CKRecord.ID: Data] = [:]
            /// During a fetch from nothing that `startOver()` began, each of the user's own zones the server listed,
            /// with every record it sent in it, so `removeUnfetched()` finds what was deleted elsewhere.
            var refetched: [CKRecordZone.ID: Set<CKRecord.ID>]?
            /// The keys of the engines that started from nothing and have not finished a fetch, whose zone deletions
            /// are the server's history rather than news.
            var fresh: Set<String> = []
        }

        init(service: any Service, session: Session, status: Status) {
            self.service = service
            self.session = session
            self.status = status
        }

        /// The engines, private first.
        var all: [any SyncEngine] {
            state.withLock { state in ["private", "shared"].compactMap { state.engines[$0] } }
        }

        /// The shared database's engine.
        var shared: (any SyncEngine)? {
            state.withLock { $0.engines["shared"] }
        }

        /// Starts both engines from the saved token, follows the app's changes, and hands the engines the pending
        /// values.
        func start() throws(DatabaseError) {
            let tokens = try session.tokens()
            let delegate = state.withLock { state in
                state.delegate = Delegate(engines: self, generation: state.generation)
                return state.delegate
            }
            if let delegate { makeEngines(from: tokens, delegate: delegate) }
            let observer = try session.observe { [weak self] transaction in
                // Only the app's own changes: the server's are already on the server.
                guard transaction.author == nil, let self else { return }
                do { try self.track(transaction.ids) } catch { logger.error("Not tracked: \(String(describing: error), privacy: .public)") }
            }
            state.withLock { $0.observer = observer }
            // A value refused for good is tried once more at each launch, since what refused it, such as a field
            // missing from the production schema, may be fixed by now.
            let refused = try session.pending().filter { $0.failure != nil }.map(\.id)
            if !refused.isEmpty {
                try session.transaction { batch in
                    for id in refused { batch.save(failure: nil, for: id) }
                }
            }
            try enroll()
        }

        /// Makes an engine for each database, starting from its state in `tokens`, or from nothing when that cannot
        /// be read.
        private func makeEngines(from tokens: [String: Token], delegate: Delegate) {
            let engines: [String: any SyncEngine] = [
                "private": service.makeEngine(for: .private, from: tokens["private"], delegate: delegate),
                "shared": service.makeEngine(for: .shared, from: tokens["shared"], delegate: delegate),
            ]
            state.withLock { state in
                state.engines = engines
                state.fresh = Set(engines.keys.filter { tokens[$0] == nil })
            }
        }

        /// Replaces the engines with new ones that start from nothing, and hands them every pending value, so their next
        /// fetch reads everything the server holds.
        ///
        /// Once the private engine's fetch ends, each value the server no longer holds is deleted, as
        /// `removeUnfetched()` describes.
        func startOver() throws(DatabaseError) {
            // Before the new engines exist, since one may start fetching as it is made.
            state.withLock { $0.refetched = [:] }
            try restart()
            try enroll()
        }

        /// Deletes each value in a zone the fetch from nothing listed that the server no longer holds: one that
        /// synced, has no change waiting to be sent, and neither came back nor was saved since the fetch began. A
        /// fetch from nothing lists only what exists, so this is how it learns of a deletion made elsewhere.
        ///
        /// It runs when the private engine reports its fetch ended, once every record the fetch brought was handled,
        /// since an engine may deliver them after `fetchChanges()` returns.
        private func removeUnfetched() throws(DatabaseError) {
            let refetched: [CKRecordZone.ID: Set<CKRecord.ID>]? = state.withLock { state in
                defer { state.refetched = nil }
                return state.refetched
            }
            guard let refetched, !refetched.isEmpty else { return }
            let pending: Set<Snapshot.ID> = Set(try session.pending().map(\.id))
            var gone: [Snapshot.ID] = []
            for (zoneID, records) in refetched {
                let zone: Zone = CKRecordServer.zone(for: zoneID, in: session)
                for type in session.schemas.keys {
                    for row in try session.fetch(type, where: .constant(true), in: zone) where row.tag != nil && !pending.contains(row.id) {
                        guard let recordID = CKRecordServer.recordID(for: row.id), !records.contains(recordID) else { continue }
                        gone.append(row.id)
                    }
                }
            }
            guard !gone.isEmpty else { return }
            logger.debug("Removing \(gone.count) values the server no longer holds")
            try session.transaction { batch in
                for id in gone { batch.delete(id: id) }
            }
        }

        /// Replaces the engines with new ones that start from nothing, as after the account changed, and ignores
        /// every later event from the old ones.
        private func restart() throws(DatabaseError) {
            try session.transaction { batch in
                batch.save(token: nil, for: "private")
                batch.save(token: nil, for: "shared")
            }
            let delegate = state.withLock { state in
                state.generation += 1
                state.zones = []
                state.sending = [:]
                let delegate = Delegate(engines: self, generation: state.generation)
                state.delegate = delegate
                return delegate
            }
            makeEngines(from: [:], delegate: delegate)
        }

        /// Handles one event from `engine`, then reports how many changes wait to be sent.
        ///
        /// The engines deliver each one's events in order, one at a time, and the two engines' events may interleave.
        func handle(_ event: Event, from engine: any SyncEngine, generation: Int) async {
            guard state.withLock({ $0.generation == generation }) else { return }
            let key = engine.scope.key
            do {
                switch event {
                case .stateUpdate(let token):
                    try session.transaction { $0.save(token: token, for: key) }
                case .accountChange(let change):
                    logger.debug("Account change in \(key, privacy: .public)")
                    // Both engines report the same change: the private one acts for both.
                    if key == "private" { try await changeAccount(change) }
                case .fetchedDatabaseChanges(let modified, let deleted):
                    logger.debug("Fetched \(modified.count) changed and \(deleted.count) removed zones in \(key, privacy: .public)")
                    try changeZones(modified: modified, deleted: deleted, fresh: state.withLock { $0.fresh.contains(key) })
                case .fetchedRecordZoneChanges(let modified, let deleted):
                    try await fetched(modified: modified, deleted: deleted)
                case .sentDatabaseChanges(let saved, let failed):
                    await sent(zones: saved, failed: failed)
                case .sentRecordZoneChanges(let saved, let failedSaves, let deleted, let failedDeletes):
                    try await sent(saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes)
                case .willFetchChanges:
                    await report { status in
                        if status.fetching.isEmpty { status.fetched = 0 }
                        status.fetching.insert(key)
                    }
                case .didFetchRecordZoneChanges(let error):
                    if let error { logger.error("Fetch failed: \(String(describing: error), privacy: .public)") }
                    await report { $0.error = error }
                case .didFetchChanges:
                    logger.debug("Fetch ended in \(key, privacy: .public)")
                    state.withLock { _ = $0.fresh.remove(key) }
                    if key == "private" { try removeUnfetched() }
                    await report { status in
                        status.fetching.remove(key)
                        status.lastFetch = .now
                    }
                case .willSendChanges:
                    await report { status in
                        if status.sending.isEmpty { status.sent = 0 }
                        status.sending.insert(key)
                    }
                case .didSendChanges:
                    // The server answered for everything this send held, so a record still remembered was never sent,
                    // and its JSON must not confirm a later send of the same record.
                    state.withLock { state in state.sending = state.sending.filter { $0.key.zoneID.key != key } }
                    try enroll()
                    await report { status in
                        status.sending.remove(key)
                        status.lastSend = .now
                    }
                }
            } catch {
                logger.error("\(String(describing: error), privacy: .public)")
                await report { $0.error = error }
            }
            let pending = all.reduce(0) { $0 + $1.pendingRecordZoneChanges.count }
            await report { $0.pending = pending }
        }

        /// The next changes `engine` sends, built from the database's pending values as they are now.
        ///
        /// A change the database no longer has pending, such as a value removed before it ever synced, or one already
        /// confirmed, is dropped from the engine instead of sent. So is a value that cannot be made into a record,
        /// such as one whose JSON is not an object: its row keeps the error until the app saves it again or the next
        /// launch.
        func nextBatch(_ scope: CKSyncEngine.SendChangesOptions.Scope, from engine: any SyncEngine, generation: Int) async -> CKSyncEngine.RecordZoneChangeBatch? {
            guard state.withLock({ $0.generation == generation }) else { return nil }
            let changes = engine.pendingRecordZoneChanges.filter { scope.contains($0) }
            guard !changes.isEmpty else { return nil }
            let rows: [CKRecord.ID: Snapshot]
            do {
                let ids = changes.compactMap(\.changedRecordID).compactMap { CKRecordServer.identifier(for: $0, in: session) }
                // A row with a failure waits for the app to save it again, so it is dropped as stale.
                let pending = try session.fetch(pending: ids).filter { $0.failure == nil }
                rows = Dictionary(pending.compactMap { row in CKRecordServer.recordID(for: row.id).map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
            } catch {
                logger.error("Pending values unreadable: \(String(describing: error), privacy: .public)")
                return nil
            }
            let stale = changes.filter { !$0.isWanted(by: rows) }
            if !stale.isEmpty { engine.remove(pendingRecordZoneChanges: stale) }
            // A record in flight waits for its answer and the tag it brings. The engine drops the change once that
            // send is saved, and a later edit still pending is handed to it again when the send ends.
            let inFlight: Set<CKRecord.ID> = state.withLock { Set($0.sending.keys) }
            let wanted = changes.filter { $0.isWanted(by: rows) && !($0.changedRecordID.map(inFlight.contains) ?? false) }
            guard !wanted.isEmpty else { return nil }
            let encoder = CKRecordEncoder(), schemas = session.schemas
            let batch = await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: wanted) { recordID in
                guard let row = rows[recordID] else { return nil }
                do {
                    return try self.sending(row, as: encoder.encode(row, in: recordID.zoneID, schema: schemas.schema(for: row.id.type)))
                } catch {
                    engine.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
                    await self.refuse(row.id, CKError(.invalidArguments, userInfo: [NSLocalizedDescriptionKey: "\(error)"]))
                    return nil
                }
            }
            if let batch { return batch }
            // Every record it held was refused, and is no longer pending in the engine, so the next ones go instead.
            return await nextBatch(scope, from: engine, generation: generation)
        }

        /// Hands the engines each pending value among `ids`, such as the app's latest changes. A value iCloud refused
        /// is among them only once the app saved it again, which cleared its error.
        func track(_ ids: Set<Snapshot.ID>) throws(DatabaseError) {
            track(try session.fetch(pending: ids).filter { $0.failure == nil })
        }

        /// Hands each of `rows` to its zone's engine, as a save, or as a removal when it has no JSON, in place of the
        /// opposite change, and creates each of the user's own zones not known to exist.
        func track(_ rows: [Snapshot]) {
            guard !rows.isEmpty else { return }
            var changes: [String: [CKSyncEngine.PendingRecordZoneChange]] = [:]
            var replaced: [String: [CKSyncEngine.PendingRecordZoneChange]] = [:]
            var zones: Set<CKRecordZone.ID> = []
            for row in rows {
                guard let recordID = CKRecordServer.recordID(for: row.id) else {
                    logger.error("\(row.id.type, privacy: .public) has an identifier that is not JSON, not sent")
                    continue
                }
                let key = recordID.zoneID.key
                let save = CKSyncEngine.PendingRecordZoneChange.saveRecord(recordID)
                let remove = CKSyncEngine.PendingRecordZoneChange.deleteRecord(recordID)
                changes[key, default: []].append(row.json == nil ? remove : save)
                replaced[key, default: []].append(row.json == nil ? save : remove)
                // A zone CloudKit would refuse is never saved: its values are refused when they are encoded.
                if row.json != nil, recordID.zoneID.isOwn, CKRecordZone.ID.accepts(name: recordID.zoneID.zoneName) {
                    zones.insert(recordID.zoneID)
                }
            }
            let (engines, created) = state.withLock { state in
                let created = zones.subtracting(state.zones)
                state.zones.formUnion(created)
                return (state.engines, created)
            }
            if !created.isEmpty {
                engines["private"]?.add(pendingDatabaseChanges: created.map { .saveZone(CKRecordZone(zoneID: $0)) })
            }
            for (key, changes) in changes {
                engines[key]?.remove(pendingRecordZoneChanges: replaced[key] ?? [])
                engines[key]?.add(pendingRecordZoneChanges: changes)
            }
        }

        /// Hands the engines pending values they do not track yet, up to `window`, leaving out those with an error,
        /// which iCloud refused for good, until the app saves them again.
        ///
        /// It waits until the engines track half a window or less, so a large upload reads the database's pending
        /// values once every half window rather than after every batch.
        func enroll() throws(DatabaseError) {
            let tracked = Set(all.flatMap { $0.pendingRecordZoneChanges.compactMap(\.changedRecordID) })
            guard tracked.count <= CKRecordServer.window / 2 else { return }
            let rows = try session.pending().lazy
                .filter { row in row.failure == nil && CKRecordServer.recordID(for: row.id).map { tracked.contains($0) } != true }
                .prefix(CKRecordServer.window - tracked.count)
            track(Array(rows))
        }

        /// Removes the user's own zone `zoneID` here, and on the server with the next send.
        func remove(_ zoneID: CKRecordZone.ID) throws(DatabaseError) {
            let engine = state.withLock { state in
                state.zones.remove(zoneID)
                return state.engines["private"]
            }
            if let engine {
                let creations = engine.pendingDatabaseChanges.filter { if case .saveZone(let zone) = $0 { zone.zoneID == zoneID } else { false } }
                engine.remove(pendingDatabaseChanges: creations)
                engine.add(pendingDatabaseChanges: [.deleteZone(zoneID)])
            }
            try session.transaction { batch in
                batch.delete(zone: CKRecordServer.zone(for: zoneID, in: session))
                batch.save(token: nil, for: zoneID.shareKey)
            }
        }

        /// Follows the account, as Apple's sample does: signing in keeps what was saved while signed out and sends it,
        /// and signing out or switching deletes everything and starts the engines over.
        ///
        /// The engines remember the account in their state, so an account changed while the app was not running is
        /// reported at the next launch.
        private func changeAccount(_ change: CKSyncEngine.Event.AccountChange.ChangeType) async throws {
            switch change {
            case .signIn:
                // Also reported each time engines start from nothing, for the same account.
                try enroll()
                await report { $0.account = .available }
            case .switchAccounts:
                try session.transaction { $0.deleteAll() }
                try restart()
                await report { status in
                    status.account = .available
                    status.failures = [:]
                }
            case .signOut:
                try session.transaction { $0.deleteAll() }
                try restart()
                await report { status in
                    status.account = .noAccount
                    status.failures = [:]
                }
            @unknown default:
                break
            }
        }

        /// Follows the zones the server added and removed.
        ///
        /// A zone removed on the server is removed here. When the user removed the app's data in Settings, everything
        /// is removed here and the engines start over. When the user reset their encrypted data while recovering
        /// their account, the server lost what it held in each zone reset, so its values are kept and sent again as
        /// new, and the engines start over.
        ///
        /// An engine that started from nothing hears of every zone ever deleted, such as one removed long ago whose
        /// name the app uses again. Those are history: they delete only values that synced, never one waiting to be
        /// sent, and never start the engines over, which would hear the same history again. A zone the same fetch
        /// lists as existing was deleted and made again, and is left as it is.
        private func changeZones(modified: [CKRecordZone.ID], deleted: [(zoneID: CKRecordZone.ID, reason: CKDatabase.DatabaseChange.Deletion.Reason)],
                                 fresh: Bool) throws(DatabaseError) {
            let deletions = deleted.filter { !modified.contains($0.zoneID) }
            let added = modified.filter(\.isOwn)
            state.withLock { state in
                state.zones.formUnion(added)
                guard state.refetched != nil else { return }
                for zoneID in added where state.refetched?[zoneID] == nil { state.refetched?[zoneID] = [] }
            }
            let deleted = deletions.map(\.zoneID)
            state.withLock { $0.zones.subtract(deleted) }
            // Each value of the zones deleted in the server's history that synced, read before the transaction.
            var synced: [Snapshot.ID] = []
            if fresh, !deletions.isEmpty {
                let pending: Set<Snapshot.ID> = Set(try session.pending().map(\.id))
                for deletion in deletions {
                    let zone = CKRecordServer.zone(for: deletion.zoneID, in: session)
                    for type in session.schemas.keys {
                        synced += try session.fetch(type, where: .constant(true), in: zone).filter { $0.tag != nil && !pending.contains($0.id) }.map(\.id)
                    }
                }
            }
            var purged = false, reset = false
            try session.transaction { batch in
                if fresh {
                    for deletion in deletions { batch.save(token: nil, for: deletion.zoneID.shareKey) }
                    for id in synced { batch.delete(id: id) }
                    return
                }
                for deletion in deletions {
                    let zone = CKRecordServer.zone(for: deletion.zoneID, in: session)
                    // A zone gone from the server took its share with it.
                    batch.save(token: nil, for: deletion.zoneID.shareKey)
                    switch deletion.reason {
                    case .purged:
                        purged = true
                    case .encryptedDataReset:
                        batch.rebase(zone: zone)
                        reset = true
                    default:
                        batch.delete(zone: zone)
                    }
                }
                if purged { batch.deleteAll() }
            }
            if purged || reset { try restart() }
        }

        /// Saves the values and removals the server sent. A zone's share is kept as a token rather than a value, so the
        /// server knows offline what the user may do in the zone. Any other record that is not a value is left out.
        private func fetched(modified: [CKRecord], deleted: [CKRecord.ID]) async throws {
            state.withLock { state in
                guard state.refetched != nil else { return }
                for record in modified { state.refetched?[record.recordID.zoneID, default: []].insert(record.recordID) }
            }
            var rows = modified.compactMap { decode($0) }
            rows += deleted.compactMap { CKRecordServer.identifier(for: $0, in: session) }.map { Snapshot(id: $0, json: nil, tag: nil) }
            let shares = modified.compactMap { $0 as? CKShare }.filter { $0.recordID.recordName == CKRecordNameZoneWideShare }
            let unshared = deleted.filter { $0.recordName == CKRecordNameZoneWideShare }.map(\.zoneID)
            try session.transaction { batch in
                for row in rows { batch.merge(snapshot: row) }
                for share in shares { batch.save(token: share.archived, for: share.recordID.zoneID.shareKey) }
                for zoneID in unshared { batch.save(token: nil, for: zoneID.shareKey) }
            }
            let count = rows.count
            logger.debug("Fetched \(modified.count) saves and \(deleted.count) removals")
            await report { $0.fetched += count }
        }

        /// Follows the zones the server saved, so a zone that failed is created again with its next value.
        private func sent(zones saved: [CKRecordZone.ID], failed: [(zoneID: CKRecordZone.ID, error: CKError)]) async {
            state.withLock { state in
                state.zones.formUnion(saved)
                state.zones.subtract(failed.map(\.zoneID))
            }
            if let error = failed.first?.error {
                logger.error("Zone not saved: \(String(describing: error), privacy: .public)")
                await report { $0.error = error }
            }
        }

        /// Confirms what the server saved and removed, and settles what it refused, as Apple's sample does.
        ///
        /// - A value changed on the server since its tag merges with the server's and is sent again.
        /// - A value the server lost since its tag is sent again as new.
        /// - A zone of the user's that was never created is created, then its value sent again.
        /// - A zone of the user's lost to an encrypted-data reset is created again, and every value in it sent again
        ///   as new.
        /// - A removal of something already gone is confirmed.
        /// - A zone gone from the server is removed here, like any removal the server sends.
        /// - A change to a zone shared read-only is undone, and the shared database fetched at once, so the owner's
        ///   latest replaces it.
        /// - Errors the engine retries itself, such as a lost network, are only reported.
        /// - A full iCloud, or a batch that failed with others, is sent again, since the engine drops it.
        /// - A record too large on its own, and any other refusal, is reported per value, and stays pending without
        ///   being sent again until the app saves it again or the next launch.
        private func sent(saved savedRecords: [CKRecord], failedSaves: [(record: CKRecord, error: CKError)], deleted: [CKRecord.ID],
                          failedDeletes: [CKRecord.ID: CKError]) async throws {
            var confirmed: [Snapshot] = [], theirs: [Snapshot] = [], retry: Set<Snapshot.ID> = [], refused: [Snapshot.ID: CKError] = [:]
            var lost: Set<Snapshot.ID> = [], readOnly: Set<Snapshot.ID> = []
            var created: Set<CKRecordZone.ID> = [], gone: Set<CKRecordZone.ID> = [], reset: Set<CKRecordZone.ID> = []
            var problem: CKError?
            state.withLock { state in
                guard state.refetched != nil else { return }
                // Saved since the fetch began, so it exists though the fetch never listed it.
                for record in savedRecords { state.refetched?[record.recordID.zoneID, default: []].insert(record.recordID) }
            }
            for record in savedRecords {
                // What was sent, never what the app saved since, which stays pending. A record holds only the keys that
                // changed, so the whole JSON comes from what was remembered, and without it the value is sent again.
                let sent = unsend(record.recordID)
                logger.debug("Saved \(record.recordID.recordName, privacy: .public), tag \(record.recordChangeTag ?? "none", privacy: .public)")
                guard let id = CKRecordServer.identifier(for: record.recordID, in: session) else { continue }
                if let sent { confirmed.append(Snapshot(id: id, json: sent, tag: record.systemFields, modified: record[CKRecord.modifiedField] as? Date ?? record.modificationDate)) } else { retry.insert(id) }
            }
            for recordID in deleted {
                if let id = CKRecordServer.identifier(for: recordID, in: session) { confirmed.append(Snapshot(id: id, json: nil, tag: nil)) }
            }
            for (recordID, error) in failedDeletes {
                guard let id = CKRecordServer.identifier(for: recordID, in: session) else { continue }
                switch error.code {
                case .unknownItem, .zoneNotFound, .userDeletedZone:
                    confirmed.append(Snapshot(id: id, json: nil, tag: nil))
                case .permissionFailure where !recordID.zoneID.isOwn:
                    readOnly.insert(id)
                    refused[id] = error
                case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated,
                     .accountTemporarilyUnavailable, .requestRateLimited, .operationCancelled:
                    problem = error
                case .quotaExceeded, .limitExceeded, .batchRequestFailed:
                    if error.code == .quotaExceeded { problem = error }
                    retry.insert(id)
                default:
                    refused[id] = error
                }
            }
            // A batch the engine sized to fit is too large only when one record is.
            let alone = savedRecords.count + failedSaves.count == 1
            for failure in failedSaves {
                let record = failure.record, error = failure.error
                _ = unsend(record.recordID)
                logger.debug("Save of \(record.recordID.recordName, privacy: .public) failed with \(error.code.rawValue), tag \(record.recordChangeTag ?? "new", privacy: .public)")
                guard let id = CKRecordServer.identifier(for: record.recordID, in: session) else { continue }
                let zoneID = record.recordID.zoneID
                switch error.code {
                case .serverRecordChanged:
                    if let server = error.serverRecord, let row = decode(server) { theirs.append(row) }
                    retry.insert(id)
                case .zoneNotFound where zoneID.isOwn && error.userInfo[CKErrorUserDidResetEncryptedDataKey] as? Bool == true:
                    // The user reset their encrypted data, which deleted the zone and everything in it, before a fetch
                    // reported it. As when a fetch reports it, the zone's values are kept and sent again as new.
                    reset.insert(zoneID)
                    retry.insert(id)
                case .zoneNotFound where zoneID.isOwn && record.recordChangeTag == nil:
                    // A new value in a zone never created.
                    created.insert(zoneID)
                    retry.insert(id)
                case .zoneNotFound, .userDeletedZone:
                    // Removed on the server, or no longer shared with the user, which the next fetch also reports.
                    gone.insert(zoneID)
                case .unknownItem:
                    lost.insert(id)
                    retry.insert(id)
                case .permissionFailure where !zoneID.isOwn:
                    readOnly.insert(id)
                    refused[id] = error
                case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated,
                     .accountTemporarilyUnavailable, .requestRateLimited, .operationCancelled:
                    problem = error
                case .limitExceeded where alone:
                    refused[id] = error
                case .quotaExceeded, .limitExceeded, .batchRequestFailed:
                    if error.code == .quotaExceeded { problem = error }
                    retry.insert(id)
                default:
                    refused[id] = error
                }
            }
            let unconfirmed = Set(try session.transaction { batch in
                for row in confirmed { batch.rebase(snapshot: row) }
                for row in theirs { batch.merge(snapshot: row) }
                // Onto nothing, so each is sent again as new.
                for id in lost { batch.rebase(id: id) }
                for id in readOnly { batch.revert(id: id) }
                for zoneID in gone {
                    batch.delete(zone: CKRecordServer.zone(for: zoneID, in: session))
                    batch.save(token: nil, for: zoneID.shareKey)
                }
                // Onto nothing, so the zone is created again and every value in it sent again as new, the rest of them
                // handed to the engine when this send ends. The reset took the zone's share with it.
                for zoneID in reset {
                    batch.rebase(zone: CKRecordServer.zone(for: zoneID, in: session))
                    batch.save(token: nil, for: zoneID.shareKey)
                }
            }.map(\.id))
            // The owner's latest replaces a change undone in a zone shared read-only, without waiting for a push.
            if !readOnly.isEmpty {
                Task { try? await self.shared?.fetch() }
            }
            for id in unconfirmed { logger.error("\(id.type, privacy: .public) not confirmed, not sent again") }
            // Saved as errors, so they wait for the app to save them again, or the next launch. A change to a zone
            // shared read-only was reverted instead.
            let failed = refused.filter { !readOnly.contains($0.key) }.mapValues(\.code)
                .merging(unconfirmed.map { ($0, CKError.Code.invalidArguments) }) { first, _ in first }
            if !failed.isEmpty {
                try session.transaction { batch in
                    for (id, code) in failed { batch.save(failure: Failure(code), for: id) }
                }
            }
            state.withLock { $0.zones.subtract(created.union(reset)) }
            for (id, error) in refused { logger.error("\(id.type, privacy: .public) refused: \(String(describing: error), privacy: .public)") }
            try track(retry)
            let sent = confirmed.map(\.id).filter { !unconfirmed.contains($0) }
            await report { status in
                status.sent += sent.count
                for id in sent { status.failures[id] = nil }
                status.failures.merge(refused) { $1 }
                if let problem { status.error = problem } else if !sent.isEmpty { status.error = nil }
            }
        }

        /// The row `record` brings, or `nil` when it is not a value, such as a zone's share, or cannot be read.
        private func decode(_ record: CKRecord) -> Snapshot? {
            guard record.recordType != CKRecord.SystemType.share, let id = CKRecordServer.identifier(for: record.recordID, in: session) else { return nil }
            do {
                return try CKRecordDecoder().decode(record, as: id, schema: session.schemas.schema(for: record.recordType))
            } catch {
                logger.error("\(record.recordID.recordName, privacy: .public) not read: \(String(describing: error), privacy: .public)")
                return nil
            }
        }

        /// Saves `error` in the row for `id`, so it waits until the app saves it again or the next launch, and reports
        /// it.
        private func refuse(_ id: Snapshot.ID, _ error: CKError) async {
            logger.error("\(id.type, privacy: .public) refused: \(String(describing: error), privacy: .public)")
            do { try session.transaction { $0.save(failure: Failure(error.code), for: id) } } catch {
                logger.error("Refusal not saved: \(String(describing: error), privacy: .public)")
            }
            await report { $0.failures[id] = error }
        }

        /// Remembers the JSON of `row`, which `record` sends, until the server answers for it.
        private func sending(_ row: Snapshot, as record: CKRecord) -> CKRecord {
            state.withLock { $0.sending[record.recordID] = row.json ?? Data() }
            logger.debug("Sending \(record.recordID.recordName, privacy: .public) in \(record.recordID.zoneID.zoneName, privacy: .public), tag \(record.recordChangeTag ?? "new", privacy: .public)")
            return record
        }

        /// The JSON of the record sent as `recordID`, which is forgotten.
        private func unsend(_ recordID: CKRecord.ID) -> Data? {
            state.withLock { $0.sending.removeValue(forKey: recordID) }
        }

        /// Applies `change` to the status, on the main actor.
        private func report(_ change: @escaping @MainActor @Sendable (Status) -> Void) async {
            let status = status
            await MainActor.run { change(status) }
        }
    }

    /// Hands the engines' events to `engines`, without keeping them alive, and only while they are its current
    /// `generation`.
    final class Delegate: CKSyncEngineDelegate {
        weak let engines: Engines?
        let generation: Int

        init(engines: Engines, generation: Int) {
            self.engines = engines
            self.generation = generation
        }

        func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
            guard let event = Event(event) else { return }
            await handle(event, from: syncEngine)
        }

        func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
            await nextBatch(context.options.scope, from: syncEngine)
        }

        /// Hands `event` from `engine` to the engines, as `handleEvent(_:syncEngine:)` does once it translated a
        /// real engine's event, such as from a test's engine.
        func handle(_ event: Event, from engine: any SyncEngine) async {
            await engines?.handle(event, from: engine, generation: generation)
        }

        /// The next batch `engine` sends among the changes `scope` holds.
        func nextBatch(_ scope: CKSyncEngine.SendChangesOptions.Scope, from engine: any SyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
            await engines?.nextBatch(scope, from: engine, generation: generation)
        }
    }
}

extension CKRecordZone.ID {
    /// Whether the zone is the user's own, in the private database, rather than shared with them.
    var isOwn: Bool { ownerName == CKCurrentUserDefaultName }

    /// The key of the zone's database in the token and among the engines.
    var key: String { isOwn ? "private" : "shared" }

    /// The key of the zone's share among the server's tokens.
    var shareKey: String { "share/\(ownerName)/\(zoneName)" }
}

extension CKShare {
    /// The share archived, to keep as a token, or `nil` when it cannot be.
    var archived: Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: self, requiringSecureCoding: true)
    }

    /// The share archived in `data`, or `nil` when it holds none.
    static func unarchived(from data: Data) -> CKShare? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKShare.self, from: data)
    }
}

private extension CKDatabase.Scope {
    /// The key of the database in the token and among the engines.
    var key: String { self == .shared ? "shared" : "private" }
}

private extension CKSyncEngine.PendingRecordZoneChange {
    /// The record this change saves or removes.
    var changedRecordID: CKRecord.ID? {
        switch self {
        case .saveRecord(let recordID), .deleteRecord(let recordID): recordID
        @unknown default: nil
        }
    }

    /// Whether `rows`, the database's pending values by record, still ask for this change.
    func isWanted(by rows: [CKRecord.ID: Database<CKRecordServer>.Snapshot]) -> Bool {
        switch self {
        case .saveRecord(let recordID): rows[recordID]?.json != nil
        case .deleteRecord(let recordID): rows[recordID].map { $0.json == nil } ?? false
        @unknown default: true
        }
    }
}
