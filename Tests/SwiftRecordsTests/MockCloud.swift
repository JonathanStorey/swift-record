import CloudKit
import Foundation
import SwiftDatabase
import SwiftDatabaseTesting
@testable import SwiftRecords
import Synchronization

/// iCloud in memory, as `CKRecordServer` meets it through its engines, so the shared sync scenarios run against the
/// server's real event handling without an account.
///
/// Each device's server gets a `MockDevice` as its service, and each of its engines is a `MockEngine` delivering the
/// events a `CKSyncEngine` delivers. The cloud behaves as CloudKit does where the server depends on it: a record
/// carries a change tag, a save with a stale tag fails with `.serverRecordChanged` and the server's record, a save
/// to a zone never saved fails with `.zoneNotFound`, a save merges only the keys the record changed, and removing
/// everything or resetting encrypted data deletes each zone with that reason. When an engine fetches is not modeled:
/// each fetch asks the cloud.
final class MockCloud: SyncHarness {
    /// One record as the cloud keeps it.
    struct Stored {
        /// The record with its change tag, or `nil` once deleted.
        var record: CKRecord?
        /// When the record last changed, in the account's order of changes.
        var sequence: Int
    }

    /// One change to an account's zones, in order.
    struct ZoneChange {
        var sequence: Int
        var zoneID: CKRecordZone.ID
        /// Why the zone was deleted, or `nil` when it was saved.
        var deletion: CKDatabase.DatabaseChange.Deletion.Reason?
    }

    /// One account's private database.
    struct Account {
        var records: [CKRecord.ID: Stored] = [:]
        var zones: Set<CKRecordZone.ID> = []
        var zoneChanges: [ZoneChange] = []
        var sequence: Int = 0
        var tags: Int = 0
    }

    struct State {
        var accounts: [String: Account] = [:]
        var refusesNextSave: Bool = false
        var redeliveries: Int = 0
    }

    let state = Mutex(State())
    /// Whether each device's server starts its engines from nothing at every fetch, as the live smoke run's do.
    let refetchesEverything: Bool
    /// The cloud's copies of asset files, removed with the cloud.
    let files: URL = FileManager.default.temporaryDirectory.appending(path: "MockCloud-\(UUID().uuidString)")

    init(refetchesEverything: Bool = false) {
        self.refetchesEverything = refetchesEverything
    }

    deinit {
        try? FileManager.default.removeItem(at: files)
    }

    func makeServer() -> CKRecordServer {
        CKRecordServer(service: MockDevice(cloud: self), refetchesEverything: refetchesEverything)
    }

    static func supports(_ fault: SyncFault) -> Bool { true }

    func apply(_ fault: SyncFault, to server: CKRecordServer) async throws {
        guard let device = server.service as? MockDevice else { return }
        switch fault {
        case .offline(let isOffline):
            device.condition.withLock { $0.isOffline = isOffline }
        case .account(let account):
            device.condition.withLock { $0.account = account }
        case .purge, .encryptedDataReset:
            guard let account = device.condition.withLock({ $0.account }) else { return }
            state.withLock { state in
                var stored: Account = state.accounts[account] ?? Account()
                for zoneID in stored.zones.sorted(by: { $0.zoneName < $1.zoneName }) {
                    stored.sequence += 1
                    stored.zoneChanges.append(ZoneChange(sequence: stored.sequence, zoneID: zoneID, deletion: fault == .purge ? .purged : .encryptedDataReset))
                }
                stored.zones = []
                stored.records = [:]
                state.accounts[account] = stored
            }
        case .refuseNextSave:
            state.withLock { $0.refusesNextSave = true }
        case .redeliver:
            state.withLock { $0.redeliveries += 1 }
        }
    }

    /// `record` with each asset file copied into the cloud, as CloudKit keeps an upload apart from the device.
    func keepingAssets(of record: CKRecord) throws -> CKRecord {
        for key in record.allKeys() {
            guard let asset = record[key] as? CKAsset, let url = asset.fileURL else { continue }
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            let copy: URL = files.appending(path: UUID().uuidString)
            try FileManager.default.copyItem(at: url, to: copy)
            record[key] = CKAsset(fileURL: copy)
        }
        return record
    }
}

/// One device's iCloud: its account, whether it is online, and its engines.
final class MockDevice: CKRecordServer.Service {
    let cloud: MockCloud
    /// The account the device is signed in to, or `nil` when signed out, and whether it is offline.
    let condition = Mutex<(account: String?, isOffline: Bool)>(("First", false))

    init(cloud: MockCloud) {
        self.cloud = cloud
    }

    func accountStatus() async throws -> CKAccountStatus {
        condition.withLock { $0.account } == nil ? .noAccount : .available
    }

    func makeEngine(for scope: CKDatabase.Scope, from state: Data?, delegate: CKRecordServer.Delegate) -> any CKRecordServer.SyncEngine {
        MockEngine(device: self, scope: scope, state: state.flatMap { try? JSONDecoder().decode(MockEngine.State.self, from: $0) } ?? MockEngine.State(), delegate: delegate)
    }
}

/// An engine for one database of a `MockDevice`, delivering the events a `CKSyncEngine` delivers when asked to fetch or
/// send. Only the private database holds records: the shared one reports account changes and nothing else.
final class MockEngine: CKRecordServer.SyncEngine {
    /// What the engine saves as its state.
    struct State: Codable {
        /// The account it last fetched from.
        var account: String?
        /// The last change it fetched, or `nil` before its first fetch, which reports what the cloud holds rather than
        /// what changed.
        var sequence: Int?
        /// The cloud's redeliveries when it last fetched.
        var redeliveries: Int = 0
    }

    let device: MockDevice
    let scope: CKDatabase.Scope
    let delegate: CKRecordServer.Delegate
    let state: Mutex<State>
    let pending = Mutex<(records: [CKSyncEngine.PendingRecordZoneChange], zones: [CKSyncEngine.PendingDatabaseChange])>(([], []))

    init(device: MockDevice, scope: CKDatabase.Scope, state: State, delegate: CKRecordServer.Delegate) {
        self.device = device
        self.scope = scope
        self.state = Mutex(state)
        self.delegate = delegate
    }

    var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { pending.withLock { $0.records } }

    func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        pending.withLock { pending in
            for change in changes where !pending.records.contains(change) { pending.records.append(change) }
        }
    }

    func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        pending.withLock { $0.records.removeAll(where: changes.contains) }
    }

    var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { pending.withLock { $0.zones } }

    func add(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
        pending.withLock { pending in
            for change in changes where !pending.zones.contains(change) { pending.zones.append(change) }
        }
    }

    func remove(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
        pending.withLock { $0.zones.removeAll(where: changes.contains) }
    }

    /// Reports an account changed since the last fetch, and returns the account to sync with, or `nil` when signed
    /// out or when the account changed to another, after which the server replaces this engine.
    private func account() async throws -> String? {
        let (account, isOffline) = device.condition.withLock { $0 }
        if isOffline { throw CKError(.networkUnavailable) }
        let previous: String? = state.withLock { $0.account }
        guard previous != account else { return account }
        let change: CKSyncEngine.Event.AccountChange.ChangeType = switch (previous, account) {
        case (nil, let current?): .signIn(currentUser: CKRecord.ID(recordName: current))
        case (let previous?, nil): .signOut(previousUser: CKRecord.ID(recordName: previous))
        case (let previous?, let current?): .switchAccounts(previousUser: CKRecord.ID(recordName: previous), currentUser: CKRecord.ID(recordName: current))
        case (nil, nil): fatalError("unchanged")
        }
        state.withLock { $0 = State(account: account) }
        await delegate.handle(.accountChange(change), from: self)
        await saveState()
        return previous == nil ? account : nil
    }

    private func saveState() async {
        guard let data = try? JSONEncoder().encode(state.withLock({ $0 })) else { return }
        await delegate.handle(.stateUpdate(data), from: self)
    }

    func fetch() async throws {
        guard let account = try await account(), scope == .private else { return }
        await delegate.handle(.willFetchChanges, from: self)
        let saved: State = state.withLock { $0 }
        let (zones, deletions, records, removals, latest) = device.cloud.state.withLock { cloud in
            let stored: MockCloud.Account = cloud.accounts[account] ?? MockCloud.Account()
            // Everything, as for a new engine, after a redelivery or with no state.
            let since: Int? = saved.redeliveries == cloud.redeliveries ? saved.sequence : nil
            let zoneChanges = stored.zoneChanges.filter { $0.sequence > since ?? 0 }
            // Like CloudKit, a fetch reports each zone's latest change only, except that an engine that starts from
            // nothing hears of every zone ever deleted, even one made again.
            let last: [CKRecordZone.ID: MockCloud.ZoneChange] = Dictionary(zoneChanges.map { ($0.zoneID, $0) }) { $1 }
            let zones: [CKRecordZone.ID] = since == nil ? Array(stored.zones) : last.values.filter { $0.deletion == nil }.map(\.zoneID)
            let deletions: [(zoneID: CKRecordZone.ID, reason: CKDatabase.DatabaseChange.Deletion.Reason)] =
                (since == nil ? zoneChanges : Array(last.values)).compactMap { change in change.deletion.map { (change.zoneID, $0) } }
            let changed = stored.records.filter { $0.value.sequence > since ?? 0 }.sorted { $0.value.sequence < $1.value.sequence }
            let records: [CKRecord] = changed.compactMap { $0.value.record?.copied(tag: $0.value.record?.recordChangeTag) }
            let removals: [CKRecord.ID] = since == nil ? [] : changed.filter { $0.value.record == nil }.map(\.key)
            return (zones, deletions, records, removals, State(account: account, sequence: stored.sequence, redeliveries: cloud.redeliveries))
        }
        if !zones.isEmpty || !deletions.isEmpty {
            await delegate.handle(.fetchedDatabaseChanges(modified: zones, deleted: deletions), from: self)
        }
        if !records.isEmpty || !removals.isEmpty {
            await delegate.handle(.fetchedRecordZoneChanges(modified: records, deleted: removals), from: self)
        }
        state.withLock { $0 = latest }
        await saveState()
        await delegate.handle(.didFetchRecordZoneChanges(error: nil), from: self)
        await delegate.handle(.didFetchChanges, from: self)
    }

    func send() async throws {
        guard let account = try await account(), scope == .private else { return }
        await delegate.handle(.willSendChanges, from: self)
        // Zones first, as CloudKit's engine sends them.
        let zoneChanges: [CKSyncEngine.PendingDatabaseChange] = pendingDatabaseChanges
        if !zoneChanges.isEmpty {
            remove(pendingDatabaseChanges: zoneChanges)
            let saved: [CKRecordZone.ID] = device.cloud.state.withLock { cloud in
                var stored: MockCloud.Account = cloud.accounts[account] ?? MockCloud.Account()
                var saved: [CKRecordZone.ID] = []
                for change in zoneChanges {
                    stored.sequence += 1
                    switch change {
                    case .saveZone(let zone):
                        stored.zones.insert(zone.zoneID)
                        stored.zoneChanges.append(MockCloud.ZoneChange(sequence: stored.sequence, zoneID: zone.zoneID))
                        saved.append(zone.zoneID)
                    case .deleteZone(let zoneID):
                        stored.zones.remove(zoneID)
                        stored.records = stored.records.filter { $0.key.zoneID != zoneID }
                        stored.zoneChanges.append(MockCloud.ZoneChange(sequence: stored.sequence, zoneID: zoneID, deletion: .deleted))
                    @unknown default:
                        break
                    }
                }
                cloud.accounts[account] = stored
                return saved
            }
            await delegate.handle(.sentDatabaseChanges(saved: saved, failed: []), from: self)
        }
        // Batches until the server has nothing more to send, or a few rounds of retries, as the engine would leave
        // the rest for later.
        for _ in 0..<20 {
            guard let batch = await delegate.nextBatch(.all, from: self) else { break }
            remove(pendingRecordZoneChanges: batch.recordsToSave.map { .saveRecord($0.recordID) } + batch.recordIDsToDelete.map { .deleteRecord($0) })
            var saved: [CKRecord] = [], failed: [(record: CKRecord, error: CKError)] = [], deleted: [CKRecord.ID] = []
            try device.cloud.state.withLock { cloud in
                var stored: MockCloud.Account = cloud.accounts[account] ?? MockCloud.Account()
                for record in batch.recordsToSave {
                    if cloud.refusesNextSave {
                        cloud.refusesNextSave = false
                        failed.append((record, CKError(.invalidArguments)))
                        continue
                    }
                    guard stored.zones.contains(record.recordID.zoneID) else {
                        failed.append((record, CKError(.zoneNotFound)))
                        continue
                    }
                    let current: CKRecord? = stored.records[record.recordID]?.record
                    guard record.recordChangeTag == current?.recordChangeTag else {
                        if let current {
                            failed.append((record, CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: current.copied(tag: current.recordChangeTag),
                                                                                            CKRecordChangedErrorClientRecordKey: record])))
                        } else {
                            failed.append((record, CKError(.unknownItem)))
                        }
                        continue
                    }
                    // Only the keys the record changed, onto what the cloud holds.
                    let merged: CKRecord = current?.copied(tag: current?.recordChangeTag) ?? CKRecord(recordType: record.recordType, recordID: record.recordID)
                    for key in record.changedKeys() { merged[key] = record[key] }
                    stored.tags += 1
                    stored.sequence += 1
                    let kept: CKRecord = try device.cloud.keepingAssets(of: merged).copied(tag: "\(stored.tags)")
                    stored.records[record.recordID] = MockCloud.Stored(record: kept, sequence: stored.sequence)
                    saved.append(kept.copied(tag: kept.recordChangeTag))
                }
                for recordID in batch.recordIDsToDelete {
                    stored.sequence += 1
                    stored.records[recordID] = MockCloud.Stored(record: nil, sequence: stored.sequence)
                    deleted.append(recordID)
                }
                cloud.accounts[account] = stored
            }
            await delegate.handle(.sentRecordZoneChanges(saved: saved, failedSaves: failed, deleted: deleted, failedDeletes: [:]), from: self)
        }
        await delegate.handle(.didSendChanges, from: self)
    }
}

extension CKRecord {
    /// A copy of the record with every field, whose change tag is `tag`, as CloudKit returns a record it saved.
    ///
    /// Only CloudKit sets a change tag, so the copy is read back from the record's archive with the tag put in place
    /// of the one archived.
    func copied(tag: String?) -> CKRecord {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        encode(with: archiver)
        archiver.finishEncoding()
        let unarchiver = try! TaggingUnarchiver(forReadingFrom: archiver.encodedData)
        unarchiver.requiresSecureCoding = true
        unarchiver.tag = tag
        defer { unarchiver.finishDecoding() }
        return CKRecord(coder: unarchiver)!
    }
}

/// Reads a record's archive with `tag` as its change tag, under the key `CKRecord(coder:)` reads it from, `"ETag"`.
private final class TaggingUnarchiver: NSKeyedUnarchiver {
    var tag: String?

    private func isTag(_ key: String) -> Bool { key.caseInsensitiveCompare("ETag") == .orderedSame }

    override func decodeObject(forKey key: String) -> Any? {
        isTag(key) ? tag.map { $0 as NSString } : super.decodeObject(forKey: key)
    }

    override func __decodeObject(ofClasses classes: Set<AnyHashable>?, forKey key: String) -> Any? {
        isTag(key) ? tag.map { $0 as NSString } : super.__decodeObject(ofClasses: classes, forKey: key)
    }

    /// A record with a tag is one the server holds, so a save of it updates rather than inserts.
    override func decodeBool(forKey key: String) -> Bool {
        key == "KnownToServer" ? tag != nil : super.decodeBool(forKey: key)
    }

    override func containsValue(forKey key: String) -> Bool {
        isTag(key) ? tag != nil : super.containsValue(forKey: key)
    }
}
