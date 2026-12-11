import CloudKit
public import SwiftUI
import Foundation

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
        let cloud = PublicStorageCloud<Element>(identity: key, container: .default())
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
        Task { @MainActor in
            guard viewState.key == key else { return }
            projection.sync.restore(projection.storage.wrappedValue)
            if reload { await projection.sync.refresh() }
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
