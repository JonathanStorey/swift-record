import CloudKit
import Foundation
import Observation
import os

@MainActor @Observable
final class PublicStorageSync<Element: Codable> {
    typealias Entry = PublicStorageCloud<Element>.Entry

    private struct Draft: Codable {
        let revision: UUID
        let value: Element?
        /// When the value was edited.
        let modified: Date
        /// The contribution the edit started from, which its save merges against when another device changed it
        /// since.
        var base: Entry?
    }

    private struct Outbox: Codable {
        var account: String?
        var drafts: [String: Draft] = [:]
    }

    private struct Snapshot: Codable {
        let confirmed: [Entry]
        let draft: Draft?
    }

    let cloud: PublicStorageCloud<Element>
    private(set) var refreshError: (any Error)?
    var isRefreshing: Bool { refreshTask != nil }
    var status: PublicStorageStatus {
        if let writeError { return .error(writeError) }
        guard draft != nil else { return .synced }
        return isOffline ? .offline : .syncing
    }

    private var entries: [Entry]?
    private var writeError: (any Error)?
    private var isOffline = false
    @ObservationIgnored private var isSending = false
    private var outbox = Outbox()
    private var draft: Draft? { outbox.account.flatMap { outbox.drafts[$0] } }
    private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var wakeup: Task<Void, Never>?
    @ObservationIgnored private var accountObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var accountGeneration = 0
    @ObservationIgnored private var confirmedRevision = 0
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var sendAfter = Date.distantPast

    init(cloud: PublicStorageCloud<Element>) {
        self.cloud = cloud
        do {
            _ = try cloud.schema()
            let file = try outboxFile()
            if FileManager.default.fileExists(atPath: file.path) {
                outbox = try JSONDecoder().decode(Outbox.self, from: Data(contentsOf: file))
            }
        } catch {
            writeError = error
            logFailure(error, during: "Preparing public storage")
        }
    }

    isolated deinit {
        wakeup?.cancel()
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
    }

    func collection(cached: Data) -> [Element] {
        let current = confirmed(cached: cached)
        let name = outbox.account.map { cloud.name(for: $0) }
        let others = current.filter { $0.name != name }.sorted { left, right in
            left.date == right.date ? left.name < right.name : left.date < right.date
        }
        var values = others.map(\.value)
        if let name, let value = contribution(named: name, in: current) {
            values.append(value)
        }
        return values
    }

    func contribution(cached: Data) -> Element? {
        guard let account = outbox.account else { return nil }
        return contribution(named: cloud.name(for: account), in: confirmed(cached: cached))
    }

    private func contribution(named name: String, in entries: [Entry]) -> Element? {
        if let draft { return draft.value }
        return entries.first { $0.name == name }?.value
    }

    func snapshot(cached: Data) -> Data? {
        guard entries != nil || draft != nil else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(Snapshot(confirmed: confirmed(cached: cached), draft: draft))
    }

    func restore(_ cached: Data) {
        if entries == nil, !cached.isEmpty {
            entries = confirmed(cached: cached)
        }
        if accountObserver == nil {
            accountObserver = observePublicStorageAccount { [weak self] in await self?.accountChanged() }
        }
    }

    /// Queues `value` as the account's contribution, or its deletion when `nil`. Before the first refresh has learned
    /// the account, it waits for that refresh, and fails with `notAuthenticated` only when no one is signed in.
    func submit(_ value: Element?, cached: Data) {
        do {
            _ = try cloud.schema()
            guard let account = outbox.account else {
                Task {
                    await refresh()
                    if outbox.account == nil {
                        writeError = CKError(.notAuthenticated)
                        logFailure(CKError(.notAuthenticated), during: "Queueing a contribution")
                    } else {
                        submit(value, cached: cached)
                    }
                }
                return
            }
            restore(cached)
            // A draft not yet sent keeps the base it started from, since the server has not seen it.
            let name: String = cloud.name(for: account)
            let base: Entry? = outbox.drafts[account].map(\.base) ?? confirmed(cached: cached).first { $0.name == name }
            outbox.drafts[account] = Draft(revision: UUID(), value: value, modified: .now, base: base)
            writeError = nil
            retryCount = 0
            sendAfter = .now.addingTimeInterval(0.5)
            scheduleWrite()
            try persist()
        } catch {
            writeError = error
            logFailure(error, during: "Queueing a contribution")
        }
    }

    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let generation = accountGeneration
        let task = Task { await load(generation: generation) }
        refreshTask = task
        await task.value
        if generation == accountGeneration {
            refreshTask = nil
        }
    }

    private func confirmed(cached: Data) -> [Entry] {
        entries ?? (try? JSONDecoder().decode(Snapshot.self, from: cached).confirmed) ?? []
    }

    private func load(generation: Int) async {
        do {
            _ = try cloud.schema()
            let account = try await currentAccount()
            guard generation == accountGeneration else { return }
            if account != outbox.account {
                outbox.account = account
                writeError = nil
                try persist()
            }
        } catch {
            guard generation == accountGeneration else { return }
            reportRefreshFailure(error, during: "Preparing the CloudKit refresh")
        }

        do {
            let revision = confirmedRevision
            let loaded = try await cloud.load(account: outbox.account)
            guard generation == accountGeneration, revision == confirmedRevision else { return }
            entries = loaded
            isOffline = false
            refreshError = nil
            publicStorageLogger.debug("CloudKit refresh succeeded. Contributions: \(loaded.count, privacy: .public)")
        } catch {
            guard generation == accountGeneration else { return }
            reportRefreshFailure(error, during: "Refreshing from CloudKit")
        }
        if draft != nil, wakeup == nil {
            scheduleWrite()
        }
    }

    private func accountChanged() async {
        accountGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        wakeup?.cancel()
        wakeup = nil
        outbox.account = nil
        writeError = nil
        do { try persist() } catch {
            writeError = error
            logFailure(error, during: "Saving the local outbox")
        }
        await refresh()
    }

    private func currentAccount() async throws -> String? {
        do {
            return try await cloud.cloudContainer.userRecordID().recordName
        } catch let error as CKError where error.code == .notAuthenticated {
            return nil
        }
    }

    private func scheduleWrite() {
        wakeup?.cancel()
        wakeup = Task {
            do {
                try await Task.sleep(for: .seconds(max(0, sendAfter.timeIntervalSinceNow)))
            } catch {
                return
            }
            wakeup = nil
            await write()
        }
    }

    private func write() async {
        guard !isSending, let account = outbox.account, let draft else { return }
        let generation = accountGeneration
        let name = cloud.name(for: account)
        let operation = draft.value == nil ? "CloudKit delete" : "CloudKit save"
        isSending = true
        writeError = nil
        defer {
            isSending = false
            if let current = self.draft, generation != accountGeneration || current.revision != draft.revision {
                scheduleWrite()
            }
        }
        do {
            let saved = try await cloud.send(draft.value, modified: draft.modified, base: draft.base, account: account)
            guard generation == accountGeneration, outbox.account == account else { return }
            publicStorageLogger.debug("\(operation, privacy: .public) succeeded")
            var confirmed = entries ?? []
            confirmed.removeAll { $0.name == name }
            if let saved { confirmed.append(saved) }
            entries = confirmed
            confirmedRevision += 1
            retryCount = 0
            isOffline = false
            if outbox.drafts[account]?.revision == draft.revision {
                outbox.drafts.removeValue(forKey: account)
            } else {
                // A later edit made while this one was in flight now starts from what was just saved.
                outbox.drafts[account]?.base = saved
            }
            do { try persist() } catch {
                writeError = error
                logFailure(error, during: "Saving the local outbox")
            }
        } catch {
            guard generation == accountGeneration, outbox.account == account else { return }
            logFailure(error, during: operation)
            let cloudError = error as? CKError
            isOffline = cloudError?.code == .networkUnavailable
            guard self.draft?.revision == draft.revision else { return }
            switch cloudError?.code {
            case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
                 .zoneBusy, .serverResponseLost, .serverRecordChanged:
                retryCount = min(retryCount + 1, 6)
                let delay = max(Double(1 << retryCount), cloudError?.retryAfterSeconds ?? 0)
                sendAfter = .now.addingTimeInterval(delay)
                publicStorageLogger.debug("Retrying \(operation, privacy: .public) in \(delay, privacy: .public) seconds")
                scheduleWrite()
            default:
                writeError = error
            }
        }
    }

    private func reportRefreshFailure(_ error: any Error, during operation: String) {
        refreshError = error
        if (error as? CKError)?.code == .networkUnavailable { isOffline = true }
        logFailure(error, during: operation)
    }

    private func logFailure(_ error: any Error, during operation: String) {
        let details = error as NSError
        publicStorageLogger.error("\(operation, privacy: .public) failed with \(details.domain, privacy: .public) code \(details.code, privacy: .public)")
    }

    private func outboxFile() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "SwiftRecords/PublicStorage", directoryHint: .isDirectory)
            .appending(path: cloud.storageKey + ".json", directoryHint: .notDirectory)
    }

    private func persist() throws {
        let file = try outboxFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(outbox).write(to: file, options: .atomic)
    }
}

private func observePublicStorageAccount(
    _ onChange: @escaping @MainActor @Sendable () async -> Void
) -> any NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { _ in
        Task { await onChange() }
    }
}
