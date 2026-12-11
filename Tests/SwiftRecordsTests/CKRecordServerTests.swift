import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Synchronization
import Testing
import Versioning

/// The server's record and zone mapping, which runs without a CloudKit container or network.
struct CKRecordServerTests {
    typealias Snapshot = Database<RecordCloud>.Snapshot

    let json = Data(#"{"id":"42","title":"A"}"#.utf8)

    func id(_ key: String = "42", in zone: Zone = .default) -> Snapshot.ID {
        Snapshot.ID(type: "Note", id: key, zone: zone)
    }

    /// A started database's session, which names zones other users share.
    func session() async throws -> Database<RecordCloud>.Session {
        let cloud = RecordCloud()
        let database = try Database(for: [], server: cloud, file: nil)
        try await database.start()
        return try #require(cloud.session.withLock { $0 })
    }

    @Test func theDefaultZoneIsTheUsersOwnDefaultZone() async throws {
        let zoneID = CKRecordServer.zoneID(for: .default)
        #expect(zoneID.zoneName == "Default")
        #expect(zoneID.ownerName == CKCurrentUserDefaultName)
        #expect(zoneID.isOwn)
        #expect(CKRecordServer.zone(for: zoneID, in: try await session()) == .default)
    }

    @Test func ownAndSharedZonesRoundTrip() async throws {
        let session = try await session()
        let own: Zone = "Work"
        let shared = session.zone(named: "Default", owner: "_abc")
        #expect(CKRecordServer.zone(for: CKRecordServer.zoneID(for: own), in: session) == own)
        #expect(CKRecordServer.zone(for: CKRecordServer.zoneID(for: shared), in: session) == shared, "Another user's default zone keeps its owner.")
        #expect(CKRecordServer.zoneID(for: own).key == "private")
        #expect(CKRecordServer.zoneID(for: shared).key == "shared")
    }

    @Test func recordsAreNamedByTypeAndIDInTheirZone() async throws {
        let session = try await session()
        let zone = session.zone(named: "Work", owner: "_abc")
        let recordID = try #require(CKRecordServer.recordID(for: id(in: zone)))
        #expect(recordID.recordName == #"Note:"42""#)
        #expect(recordID.zoneID == CKRecordZone.ID(zoneName: "Work", ownerName: "_abc"))
        #expect(CKRecordServer.identifier(for: recordID, in: session) == id(in: zone))
    }

    @Test func aZonesShareIsNotAValue() async throws {
        let zoneID = CKRecordServer.zoneID(for: .default)
        let recordID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)
        #expect(CKRecordServer.identifier(for: recordID, in: try await session()) == nil)
    }

    @Test func anUnregisteredTypeRoundTripsThroughItsJSONField() async throws {
        let session = try await session()
        let zone = session.zone(named: "Groceries", owner: "_abc")
        let zoneID = CKRecordServer.zoneID(for: zone)
        let schema = [String: JSONSchema]().schema(for: "Note")
        let record = try CKRecordEncoder().encode(Snapshot(id: id(in: zone), json: json, tag: nil), in: zoneID, schema: schema)
        #expect(record.recordType == "Note")
        #expect(record.recordID == CKRecordServer.recordID(for: id(in: zone)))
        #expect(record["title"] == nil, "A type without a schema declares no fields.")
        let identifier = try #require(CKRecordServer.identifier(for: record.recordID, in: session))
        let snapshot: Snapshot = try CKRecordDecoder().decode(record, as: identifier, schema: schema)
        #expect(snapshot.id == id(in: zone))
        #expect(snapshot.json == json)
        #expect(snapshot.tag == record.systemFields)
    }

    @Test func aTagRestoresOnlyTheRecordItWasTakenFrom() throws {
        let zoneID = CKRecordServer.zoneID(for: .default), schema = JSONSchema.object([])
        let original = CKRecord(recordType: "Note", recordID: try #require(CKRecordServer.recordID(for: id())))
        let record = try CKRecordEncoder().encode(Snapshot(id: id(), json: json, tag: original.systemFields), in: zoneID, schema: schema)
        #expect(record.recordID == original.recordID)
        let other = CKRecord(recordType: "Note", recordID: try #require(CKRecordServer.recordID(for: id("7"))))
        let fresh = try CKRecordEncoder().encode(Snapshot(id: id(), json: json, tag: other.systemFields), in: zoneID, schema: schema)
        #expect(fresh.recordID.recordName == #"Note:"42""#)
    }

    @Test func aZonesShareIsKeptArchived() throws {
        let zoneID = CKRecordZone.ID(zoneName: "Work", ownerName: "_abc")
        let share = CKShare(recordZoneID: zoneID)
        let token = try #require(share.archived)
        #expect(CKShare.unarchived(from: token)?.recordID == share.recordID)
        #expect(CKShare.unarchived(from: Data("not a share".utf8)) == nil)
    }

    @Test func eachZonesShareHasAKeyOfItsOwn() {
        let own = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)
        let shared = CKRecordZone.ID(zoneName: "Work", ownerName: "_abc")
        #expect(own.shareKey != shared.shareKey)
        #expect(!["private", "shared"].contains(own.shareKey))
    }
}
