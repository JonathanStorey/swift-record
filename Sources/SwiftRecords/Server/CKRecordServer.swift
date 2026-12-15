public import CloudKit
public import Foundation
public import Observation
public import SwiftDatabase
import Synchronization
public import Versioning

/// A database that syncs with the signed-in user's iCloud, as `LocalDatabase` is one that never syncs.
///
/// ```swift
/// WindowGroup { NoteList() }
///     .database(for: [Note.self], server: CKRecordServer())
///
/// @Environment(CloudDatabase.Context.self) private var context
/// ```
public typealias CloudDatabase = Database<CKRecordServer>

/// Syncs a `Database` with the signed-in user's iCloud through `CKSyncEngine`: one engine for the private database,
/// which holds the user's own zones, and one for the shared database, which holds zones other users shared with them.
///
/// Each value is one record in its zone, named `<type>:<id as JSON>`, whose fields are the value's top-level keys, as
/// `CKRecordEncoder` writes them, and a change sends only the keys that changed. Each `Zone` is a CloudKit zone of the
/// same name: the user's own when it has no owner, created on its first save, such as `Zone.default`, and otherwise
/// one another user shared with them.
///
/// Call the database's `start()` at launch. From then on the engines sync on their own: after the app's changes, and
/// when a push arrives. `sync()` syncs now and throws what fails. The app needs the iCloud capability with CloudKit
/// and its container, the Remote notifications background mode, and `CKSharingSupported` in its Info.plist to accept
/// shares. Use one server, and one database, per container.
public final class CKRecordServer: SyncableServer {
    /// What the server keeps between launches: each engine's state, encoded as JSON, under its database's key,
    /// `"private"` or `"shared"`, and each zone's share, archived, under a key of its own.
    public typealias Token = Data
    /// The record's system fields as CloudKit last returned them, which let the next save update that record.
    public typealias Tag = CKRecord.SystemFields

    /// Why iCloud refused a value for good, kept in its row until the app saves it again or the next launch.
    public struct Failure: Error, Codable, Hashable, Sendable {
        /// The refusal's code, such as `.limitExceeded` for a record too large.
        public let code: CKError.Code

        public init(_ code: CKError.Code) { self.code = code }

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(Int.self)
            code = CKError.Code(rawValue: raw) ?? .internalError
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(code.rawValue)
        }
    }

    /// The container whose private and shared databases the server syncs.
    ///
    /// - Precondition: The server was made with a container, as every server outside swift-record's own tests is.
    public var container: CKContainer {
        guard let container = service as? CKContainer else { preconditionFailure("A server made for tests has no container.") }
        return container
    }
    /// Where the account's status and the engines come from: the container, or a test's stand-in for iCloud.
    let service: any Service
    /// What the engines are doing, for the app to show.
    public let status = Status()
    /// The engines, once the database started the server.
    let engines = Mutex<Engines?>(nil)

    /// A server for `container`.
    public init(container: CKContainer = .default()) {
        self.service = container
        self.refetchesEverything = false
    }

    /// A server for `container` whose every fetch starts its engines from nothing, so it reads everything iCloud holds
    /// rather than what changed, for a live test running two devices in one process.
    ///
    /// An engine leaves out what its own device changed, and two servers in one process are one device, so neither
    /// would see the other's changes. A fetch from nothing lists every record that exists, so it sees them, and a
    /// synced value with no change to send that did not come back is deleted, as removed elsewhere. Never use it in
    /// an app.
    @_spi(Testing) public init(container: CKContainer, refetchesEverything: Bool) {
        self.service = container
        self.refetchesEverything = refetchesEverything
    }

    /// A server whose account and engines come from `service`, such as a test's stand-in for iCloud, and whose every
    /// fetch starts from nothing when `refetchesEverything` is true.
    init(service: any Service, refetchesEverything: Bool = false) {
        self.service = service
        self.refetchesEverything = refetchesEverything
    }

    /// Whether each fetch starts the engines from nothing, for a live test.
    let refetchesEverything: Bool

    /// Starts an engine for the private database and one for the shared database, from the state last saved.
    ///
    /// Every pending value is handed to the engines, so a change saved before the start, or while the last state
    /// was not saved yet, is still sent.
    public func start(session: Database<CKRecordServer>.Session) async throws {
        let engines = Engines(service: service, session: session, status: status)
        // A server started again, such as after a failure, replaces the engines it had.
        self.engines.withLock { $0 = engines }
        try engines.start()
        let account = (try? await service.accountStatus()) ?? .couldNotDetermine
        await MainActor.run { [status] in status.account = account }
    }

    /// The schema of `type`, or a refusal of a type CloudKit cannot hold, which fails `Database.init` while the app is
    /// being written rather than at the type's first send.
    ///
    /// A type is refused when its name is not an ASCII letter followed by ASCII letters, digits and underscores, such
    /// as a generic type's `Box<Int>`, when it has an `@Asset` below its top level, or when it has an `@Encrypted` value
    /// that would be sent in the plain `json` field.
    public func schema(for type: any Codable.Type) throws -> JSONSchema {
        try JSONSchema(record: type)
    }

    /// Asks the private database's engine, then the shared one's, to fetch, and throws what fails.
    ///
    /// An engine fetches only once a push, its start or the app coming to the foreground told it something changed,
    /// so this can return without asking the server. The app registers for remote notifications so pushes arrive.
    ///
    /// Engines that replace these while they fetch, as after the account changed or the user removed or reset
    /// the app's data, fetch too, so the sync ends with what the server now holds.
    ///
    /// A partial failure is not thrown: the engine reports each record it holds as an event, which settles it.
    public func fetchChanges(into session: Database<CKRecordServer>.Session) async throws {
        if refetchesEverything { try started().startOver() }
        var fetched: Set<ObjectIdentifier> = []
        while let engine = try started().all.first(where: { !fetched.contains(ObjectIdentifier($0)) }) {
            fetched.insert(ObjectIdentifier(engine))
            do { try await engine.fetch() } catch let error as CKError where error.code == .partialFailure {}
        }
    }

    /// Sends every pending change now, to the private database, then the shared one, and throws what fails.
    ///
    /// A partial failure is not thrown: the engine reports each refused record as an event, which merges, retries or
    /// saves its failure, as `status.failures` then shows.
    public func sendChanges(from session: Database<CKRecordServer>.Session) async throws {
        for engine in try started().all {
            do { try await engine.send() } catch let error as CKError where error.code == .partialFailure {}
        }
    }

    /// Removes `zone` and every value in it, on every device, when it is the user's own. When another user shared it,
    /// the user leaves it instead, which removes it only for them.
    public func remove(zone: Zone) async throws {
        let zoneID = Self.zoneID(for: zone)
        guard zoneID.isOwn else { return try await stopSharing(zone: zone) }
        try started().remove(zoneID)
    }

    /// The share of the user's own `zone`, which shares every value in it, saved first when there is none.
    ///
    /// Give it to `UICloudSharingController` or `ShareLink` to invite participants, or set its title and permissions
    /// and save it again. Values the participants save sync to the user like any other.
    public func share(zone: Zone) async throws -> CKShare {
        let zoneID = Self.zoneID(for: zone)
        guard zoneID.isOwn else { throw CKError(.permissionFailure, userInfo: [NSLocalizedDescriptionKey: "Only a zone's owner can share it."]) }
        let database = container.privateCloudDatabase
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            if let share = try await database.record(for: shareID) as? CKShare { return share }
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {}
        // The zone may exist only here so far.
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        let saved = try await database.modifyRecords(saving: [CKShare(recordZoneID: zoneID)], deleting: []).saveResults[shareID]?.get()
        guard let share = saved as? CKShare else { throw CKError(.internalError) }
        return share
    }

    /// Stops sharing `zone`: every participant loses it when it is the user's own, and the user leaves it when
    /// another user shared it, which removes it here.
    public func stopSharing(zone: Zone) async throws {
        let engines = try started()
        let zoneID = Self.zoneID(for: zone)
        let shareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        do {
            _ = try await (zoneID.isOwn ? container.privateCloudDatabase : container.sharedCloudDatabase).deleteRecord(withID: shareID)
        } catch let error as CKError where error.code == .unknownItem {}
        // The zone leaves the shared database, which its next fetch reports.
        if !zoneID.isOwn { try await engines.shared?.fetch() }
    }

    /// What the user may do in `zone`: `.readWrite` in a zone of their own, and in a zone another user shared, what
    /// its share last fetched allows them, or `.unknown` until the share arrives or before the database starts.
    ///
    /// Let the user edit only where they may write. An edit that slips through to a read-only zone is refused by
    /// iCloud and undone, and the zone is fetched at once, so the owner's latest replaces it.
    public func permission(for zone: Zone) -> CKShare.ParticipantPermission {
        let zoneID = Self.zoneID(for: zone)
        guard !zoneID.isOwn else { return .readWrite }
        guard let token = try? engines.withLock({ $0 })?.session.token(for: zoneID.shareKey) else { return .unknown }
        return CKShare.unarchived(from: token)?.currentUserParticipant?.permission ?? .unknown
    }

    /// Accepts a share the user opened, such as in `windowScene(_:userDidAcceptCloudKitShareWith:)`, and fetches its
    /// zone, whose values then arrive in a `Zone` with the sharer as `owner`.
    public func accept(_ metadata: CKShare.Metadata) async throws {
        _ = try await container.accept(metadata)
        try await started().shared?.fetch()
    }

    /// The engines, or an error when the database has not started the server.
    private func started() throws -> Engines {
        guard let engines = engines.withLock({ $0 }) else {
            throw CKError(.internalError, userInfo: [NSLocalizedDescriptionKey: "Call the database's start() before using its server."])
        }
        return engines
    }
}

extension CKRecordServer {
    /// What the server's engines are doing, for the app to show, such as a progress indicator or a sync error.
    ///
    /// It is observable, so SwiftUI updates a view that reads it.
    @MainActor @Observable public final class Status {
        /// Whether either engine is fetching.
        public var isFetching: Bool { !fetching.isEmpty }
        /// Whether either engine is sending.
        public var isSending: Bool { !sending.isEmpty }
        /// Values fetched since the current or last fetch began.
        public internal(set) var fetched = 0
        /// Changes the server confirmed since the current or last send began.
        public internal(set) var sent = 0
        /// Changes the engines are waiting to send. During a large first upload, the database hands them over a
        /// thousand at a time, so more may wait in the database.
        public internal(set) var pending = 0
        /// When a fetch last ended.
        public internal(set) var lastFetch: Date?
        /// When a send last ended.
        public internal(set) var lastSend: Date?
        /// Whether the user is signed in to iCloud.
        public internal(set) var account = CKAccountStatus.couldNotDetermine
        /// What stopped the last fetch or send, such as the network or a full iCloud, or `nil` once one succeeds.
        public internal(set) var error: (any Error)?
        /// Each value iCloud refused for a reason that retrying will not fix, such as a record too large, and each
        /// value that cannot be made into a record, as `.invalidArguments`. A change to a zone shared read-only is
        /// undone. Any other stays pending with the error's code saved in its row, and is tried again once the app
        /// saves it again, or at the next launch.
        public internal(set) var failures: [Database<CKRecordServer>.Snapshot.ID: CKError] = [:]

        /// The databases fetching and sending: `"private"` or `"shared"`.
        var fetching: Set<String> = []
        var sending: Set<String> = []

        nonisolated init() {}
    }
}
