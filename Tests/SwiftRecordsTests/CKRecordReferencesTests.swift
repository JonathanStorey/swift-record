import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// `@References` properties sent as lists of `CKRecord.Reference` and read back, which runs without a CloudKit
/// container or network.
struct CKRecordReferencesTests {
    struct Tag: Codable, Identifiable {
        var id: String
    }

    struct Part: Codable, Identifiable {
        var id: Int
    }

    struct Card: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        @References(to: Tag.self) var tagIDs: [Tag.ID]
        @References(to: Part.self, .deleteSelf) var partIDs: [Part.ID]
    }

    struct Drawer: Codable {
        @References(to: Tag.self) var tagIDs: [Tag.ID]
    }

    /// References inside a nested object, which CloudKit cannot hold as references.
    struct Cabinet: Codable, Identifiable {
        var id: String
        var drawer: Drawer
    }

    typealias Row = Database<Local>.Row

    let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)
    let json = Data(#"{"id":"1","partIDs":[3,1,2],"tagIDs":["T2","T1"],"title":"T"}"#.utf8)

    /// A card holding references, which only decoding can make.
    func card() throws -> Card {
        try JSONDecoder().decode(Card.self, from: json)
    }

    @Test func aListIsCKReferencesInOrderInTheSameZone() throws {
        let record = try CKRecordEncoder().encode(card(), in: zone)
        let tags = try #require(record["tagIDs"] as? [CKRecord.Reference])
        #expect(tags.map(\.recordID) == [CKRecord.ID(recordName: #"Tag:"T2""#, zoneID: zone), CKRecord.ID(recordName: #"Tag:"T1""#, zoneID: zone)])
        #expect(tags.allSatisfy { $0.action == .none })
        let parts = try #require(record["partIDs"] as? [CKRecord.Reference])
        #expect(parts.map(\.recordID.recordName) == ["Part:3", "Part:1", "Part:2"])
        #expect(parts.allSatisfy { $0.action == .deleteSelf })
        #expect(record["json"] == nil)
    }

    @Test func anEmptyListHasNoField() throws {
        let record = try CKRecordEncoder().encode(Card(id: "1", title: "T"), in: zone)
        #expect(record["tagIDs"] == nil)
        #expect(try CKRecordDecoder().decode(Card.self, from: record) == Card(id: "1", title: "T"))
    }

    @Test func aValueRoundTrips() throws {
        let card = try card()
        let decoded = try CKRecordDecoder().decode(Card.self, from: CKRecordEncoder().encode(card, in: zone))
        #expect(decoded == card)
        #expect(decoded.tagIDs == ["T2", "T1"])
        #expect(decoded.partIDs == [3, 1, 2])
    }

    @Test func aRowRoundTrips() throws {
        let schema = try JSONSchema(for: Card.self)
        let row = Row(id: Row.ID(type: "Card", id: "1", zone: nil), json: json, tag: nil)
        let record = try CKRecordEncoder().encode(row, in: zone, schema: schema)
        let decoded = try CKRecordDecoder().decode(Row.self, from: record, in: nil, schema: schema)
        #expect(try JSONDecoder().decode(Card.self, from: #require(decoded.json)) == card())
    }

    @Test func aReferenceToAnotherTypeIsLeftOut() throws {
        let record = try CKRecordEncoder().encode(card(), in: zone)
        record["tagIDs"] = [
            CKRecord.Reference(recordID: CKRecord.ID(recordName: #"Tag:"T2""#, zoneID: zone), action: .none),
            CKRecord.Reference(recordID: CKRecord.ID(recordName: #"Other:"X""#, zoneID: zone), action: .none),
        ] as NSArray
        #expect(try CKRecordDecoder().decode(Card.self, from: record).tagIDs == ["T2"])
    }

    @Test func aNestedListThrows() {
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(Cabinet(id: "1", drawer: Drawer()), in: zone) }
    }
}
