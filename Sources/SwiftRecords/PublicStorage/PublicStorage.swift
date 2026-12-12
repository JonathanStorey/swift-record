public import CloudKit
public import SwiftUI
import Foundation
import Versioning

/// The state of the current account's contribution.
public enum PublicStorageStatus: Sendable {
    /// No local edits are pending.
    case synced
    /// A write is queued, in flight, or scheduled for another attempt.
    case syncing
    /// A pending write is waiting for a network connection.
    case offline
    /// A write needs attention.
    case error(any Error)
}

/// A public CloudKit collection with one writable contribution per iCloud account.
///
/// Read the collection through the wrapped property. Save or delete the account's contribution
/// through the projected property. Writes update the local view immediately
/// and sync after a short debounce. The scene restores a lightweight snapshot while CloudKit refreshes.
@MainActor @propertyWrapper
public struct PublicStorage<Element: Codable>: DynamicProperty {
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage private var data: Data
    @State private var viewState = ViewState()

    private let cloud: PublicStorageCloud<Element>

    /// Uses the app's default CloudKit container. Other contributions appear oldest first, with yours last.
    public init(_ key: String) {
        let cloud = PublicStorageCloud<Element>(identity: key)
        self.cloud = cloud
        self._data = SceneStorage(wrappedValue: Data(), "SwiftRecords.PublicStorage." + cloud.storageKey)
    }

    public var wrappedValue: [Element] {
        sync.collection(cached: data)
    }

    public var projectedValue: Projection {
        Projection(sync: sync, storage: $data)
    }

    /// Reloads the public collection and retries pending changes.
    public func refresh() async {
        await projectedValue.refresh()
    }

    public nonisolated func update() {
        MainActor.assumeIsolated { updateOnMainActor() }
    }

    private var sync: PublicStorageSync<Element> {
        if let current = viewState.sync, current.cloud.storageKey == cloud.storageKey {
            return current
        }
        let current = PublicStorageRegistry.shared.sync(for: cloud)
        viewState.sync = current
        return current
    }

    private func updateOnMainActor() {
        let projection = projectedValue
        let key = cloud.storageKey
        let reload = viewState.key != key || (scenePhase == .active && viewState.phase != .active)
        viewState.key = key
        viewState.phase = scenePhase
        // Only a new key or a return to `.active` has anything to restore or reload.
        guard reload else { return }
        Task { @MainActor in
            guard viewState.key == key else { return }
            projection.sync.restore(projection.storage.wrappedValue)
            await projection.sync.refresh()
            guard viewState.key == key else { return }
            projection.saveSnapshot()
        }
    }

    /// Reads, edits, and tracks sync for the current account's contribution.
    @MainActor
    public struct Projection {
        fileprivate let sync: PublicStorageSync<Element>
        fileprivate let storage: Binding<Data>

        public var value: Element? { sync.contribution(cached: storage.wrappedValue) }
        public var status: PublicStorageStatus { sync.status }
        public var isRefreshing: Bool { sync.isRefreshing }
        public var refreshError: (any Error)? { sync.refreshError }

        /// Assigning a value queues a save. Assigning `nil` queues a deletion.
        public var binding: Binding<Element?> {
            Binding(get: { @MainActor in value }, set: { @MainActor in submit($0) })
        }

        public func save(_ value: Element) {
            submit(value)
        }

        public func delete() {
            submit(nil)
        }

        /// Reloads the public collection and retries pending changes.
        public func refresh() async {
            sync.restore(storage.wrappedValue)
            await sync.refresh()
            saveSnapshot()
        }

        private func submit(_ value: Element?) {
            sync.submit(value, cached: storage.wrappedValue)
            saveSnapshot()
        }

        fileprivate func saveSnapshot() {
            let cached = storage.wrappedValue
            if let snapshot = sync.snapshot(cached: cached), snapshot != cached {
                storage.wrappedValue = snapshot
            }
        }
    }

    private final class ViewState {
        var sync: PublicStorageSync<Element>?
        var key: String?
        var phase: ScenePhase?
    }
}

/// Multiple windows showing the same collection share one write queue.
@MainActor
private final class PublicStorageRegistry {
    static let shared = PublicStorageRegistry()

    private struct Key: Hashable {
        let scope: String
        let element: ObjectIdentifier
    }

    private final class Reference {
        weak var value: AnyObject?
        init(_ value: AnyObject) { self.value = value }
    }

    private var sessions: [Key: Reference] = [:]

    func sync<Element: Codable>(for cloud: PublicStorageCloud<Element>) -> PublicStorageSync<Element> {
        let key = Key(scope: cloud.storageKey, element: ObjectIdentifier(Element.self))
        if let current = sessions[key]?.value as? PublicStorageSync<Element> { return current }
        sessions = sessions.filter { $0.value.value != nil }
        let current = PublicStorageSync(cloud: cloud)
        sessions[key] = Reference(current)
        return current
    }
}

extension PublicStorage where Element: Equatable {
    /// Plays a contribution's life against the public database of `container`, in the collection `key`, and returns
    /// what went wrong, and a note on each step, such as the creator CloudKit reports for the account's own record.
    ///
    /// It saves `first`, reads it back directly and through the collection's query, then saves `second` over it.
    /// Then it saves `third` as another of the account's devices would, edited from `first` without having seen
    /// `second`, which must merge with `second` into `merged`. Then it deletes the contribution.
    @_spi(Testing)
    public static func check(_ first: Element, then second: Element, meanwhile third: Element, merging merged: Element,
                             key: String, in container: CKContainer) async -> (problems: [String], notes: [String]) {
        let cloud = PublicStorageCloud<Element>(identity: key, container: container)
        var problems: [String] = [], notes: [String] = []
        do {
            let schema: JSONSchema = try cloud.schema()
            let account: String = try await container.userRecordID().recordName
            let id = CKRecord.ID(recordName: cloud.name(for: account))
            let original: PublicStorageCloud<Element>.Entry? = try await cloud.send(first, modified: .now, base: nil, account: account)
            if original?.value != first { problems.append("The save answered \(String(describing: original?.value)), not \(first).") }
            let record: CKRecord = try await container.publicCloudDatabase.record(for: id)
            notes.append("CloudKit names the account's own record's creator \(record.creatorUserRecordID?.recordName ?? "nil"); the account is \(account).")
            let own: Element? = try await cloud.own(account: account, schema: schema)?.value
            if own != first { problems.append("Reading the contribution by name found \(String(describing: own)), not \(first).") }
            do {
                let listed: [Element] = try await cloud.load(account: nil).map(\.value)
                notes.append("The collection's query listed \(listed.count) contribution(s).")
            } catch {
                notes.append("The collection's query failed, so its indexes may be missing: \(error)")
            }
            let edited: Element? = try await cloud.send(second, modified: .now, base: original, account: account)?.value
            var reread: Element? = try await cloud.own(account: account, schema: schema)?.value
            if edited != second || reread != second {
                problems.append("After the edit, the save answered \(String(describing: edited)) and a read found \(String(describing: reread)), not \(second).")
            }
            let stale: Element? = try await cloud.send(third, modified: .now, base: original, account: account)?.value
            reread = try await cloud.own(account: account, schema: schema)?.value
            if stale != merged || reread != merged {
                problems.append("After an edit from a device that missed the last one, the save answered \(String(describing: stale)) and a read found \(String(describing: reread)), not \(merged).")
            }
            _ = try await cloud.send(nil, modified: .now, base: nil, account: account)
            if let left = try await cloud.own(account: account, schema: schema)?.value {
                problems.append("After the deletion, a read still found \(left).")
            }
        } catch {
            problems.append("The check threw \(error)")
        }
        return (problems, notes)
    }
}
