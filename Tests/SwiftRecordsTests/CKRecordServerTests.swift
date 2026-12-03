import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// The server's record and zone mapping, which runs without a CloudKit container or network.
struct CKRecordServerTests {
    typealias Row = Database<CKRecordServer>.Row

    let json = Data(#"{"id":"42","title":"A"}"#.utf8)

    func id(_ key: String = "42", in zone: CKRecordServer.ZoneID? = nil) -> Row.ID {
        Row.ID(type: "Note", id: key, zone: zone)
    }

    @Test func theDefaultZoneIsTheUsersOwnSwiftDatabaseZone() {
        let zoneID = CKRecordServer.zoneID(for: nil)
        #expect(zoneID.zoneName == "SwiftDatabase")
        #expect(zoneID.ownerName == CKCurrentUserDefaultName)
        #expect(zoneID.isOwn)
        #expect(CKRecordServer.zone(for: zoneID) == nil)
    }

    @Test func ownAndSharedZonesRoundTrip() {
        let own = CKRecordServer.ZoneID(name: "Work")
        let shared = CKRecordServer.ZoneID(name: "SwiftDatabase", owner: "_abc")
        #expect(CKRecordServer.zone(for: CKRecordServer.zoneID(for: own)) == own)
        #expect(CKRecordServer.zone(for: CKRecordServer.zoneID(for: shared)) == shared, "Another user's default zone keeps its owner.")
        #expect(CKRecordServer.zoneID(for: own).key == "private")
        #expect(CKRecordServer.zoneID(for: shared).key == "shared")
    }

    @Test func recordsAreNamedByTypeAndIDInTheirZone() throws {
        let zone = CKRecordServer.ZoneID(name: "Work", owner: "_abc")
        let recordID = try #require(CKRecordServer.recordID(for: id(in: zone)))
        #expect(recordID.recordName == #"Note:"42""#)
        #expect(recordID.zoneID == CKRecordZone.ID(zoneName: "Work", ownerName: "_abc"))
        #expect(CKRecordServer.identifier(for: recordID) == id(in: zone))
    }

    @Test func aZonesShareIsNotAValue() {
        let zoneID = CKRecordServer.zoneID(for: nil)
        #expect(CKRecordServer.identifier(for: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zoneID)) == nil)
        #expect(throws: DecodingError.self) {
            try CKRecordDecoder().decode(Row.self, from: CKShare(recordZoneID: zoneID), in: nil, schema: .object([]))
        }
    }

    @Test func anUnregisteredTypeRoundTripsThroughItsJSONField() throws {
        let zone = CKRecordServer.ZoneID(name: "Groceries", owner: "_abc")
        let zoneID = CKRecordServer.zoneID(for: zone)
        let schema = [String: JSONSchema]().schema(for: "Note")
        let record = try CKRecordEncoder().encode(Row(id: id(in: zone), json: json, tag: nil), in: zoneID, schema: schema)
        #expect(record.recordType == "Note")
        #expect(record.recordID == CKRecordServer.recordID(for: id(in: zone)))
        #expect(record["title"] == nil, "A type without a schema declares no fields.")
        let row = try CKRecordDecoder().decode(Row.self, from: record, in: CKRecordServer.zone(for: record.recordID.zoneID), schema: schema)
        #expect(row.id == id(in: zone))
        #expect(row.json == json)
        #expect(row.tag == record.systemFields.data)
    }

    @Test func aTagRestoresOnlyTheRecordItWasTakenFrom() throws {
        let zoneID = CKRecordServer.zoneID(for: nil), schema = JSONSchema.object([])
        let original = CKRecord(recordType: "Note", recordID: try #require(CKRecordServer.recordID(for: id())))
        let record = try CKRecordEncoder().encode(Row(id: id(), json: json, tag: original.systemFields.data), in: zoneID, schema: schema)
        #expect(record.recordID == original.recordID)
        let other = CKRecord(recordType: "Note", recordID: try #require(CKRecordServer.recordID(for: id("7"))))
        let fresh = try CKRecordEncoder().encode(Row(id: id(), json: json, tag: other.systemFields.data), in: zoneID, schema: schema)
        #expect(fresh.recordID.recordName == #"Note:"42""#)
    }

    @Test func aZonesShareIsKeptArchived() throws {
        let zoneID = CKRecordServer.zoneID(for: CKRecordServer.ZoneID(name: "Work", owner: "_abc"))
        let share = CKShare(recordZoneID: zoneID)
        let token = try #require(share.archived)
        #expect(CKShare.unarchived(from: token)?.recordID == share.recordID)
        #expect(CKShare.unarchived(from: Data("not a share".utf8)) == nil)
    }

    @Test func eachZonesShareHasAKeyOfItsOwn() {
        let own = CKRecordServer.zoneID(for: CKRecordServer.ZoneID(name: "Work"))
        let shared = CKRecordServer.zoneID(for: CKRecordServer.ZoneID(name: "Work", owner: "_abc"))
        #expect(own.shareKey != shared.shareKey)
        #expect(!["private", "shared"].contains(own.shareKey))
    }
}
