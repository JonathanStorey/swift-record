import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// Reading records back, which runs without a CloudKit container or network.
struct CKRecordDecoderTests {
    struct Inner: Codable, Equatable { var a: Int }

    struct Item: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        var count: Int
        var ratio: Double
        var isOn: Bool
        var created: Date
        var price: Decimal
        var photo: Data
        var link: URL
        var tags: [String]
        var scores: Set<Int>
        var flags: [Bool]
        var note: String?
        var inner: Inner
    }

    let item = Item(
        id: "a/1", title: "A", count: 3, ratio: 0.5, isOn: true, created: Date(timeIntervalSinceReferenceDate: 812_345_678.25),
        price: Decimal(string: "0.1")!, photo: Data([0, 1, 254, 255]), link: URL(string: "https://example.com/a")!,
        tags: ["x", "y"], scores: [7], flags: [false, true], note: nil, inner: Inner(a: 1)
    )
    let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)

    @Test(arguments: [CKRecordEncoder.DateEncodingStrategy.deferredToDate, .timestamp])
    func aValueRoundTrips(_ strategy: CKRecordEncoder.DateEncodingStrategy) throws {
        var encoder = CKRecordEncoder()
        encoder.dateEncodingStrategy = strategy
        let record = try encoder.encode(item, in: zone)
        #expect(try CKRecordDecoder().decode(Item.self, from: record) == item)
    }

    @Test func theJSONHasSortedKeys() throws {
        let record = try CKRecordEncoder().encode(item, in: zone)
        let json = String(decoding: try CKRecordDecoder().decode(record, schema: try JSONSchema(for: Item.self)), as: UTF8.self)
        #expect(json.hasPrefix(#"{"count":3,"created":812345678.25,"flags":[false,true],"id":"a/1","inner":{"a":1},"isOn":true,"#))
        #expect(json.contains(#""price":0.1,"#), "A Decimal reads back as its exact number.")
    }

    @Test func aRecordOfAnotherTypeThrows() throws {
        struct Other: Codable { var title: String }
        let record = try CKRecordEncoder().encode(item, in: zone)
        #expect(throws: DecodingError.self) { try CKRecordDecoder().decode(Other.self, from: record) }
    }

    @Test func aCorruptJSONFieldThrows() throws {
        let record = try CKRecordEncoder().encode(item, in: zone)
        record["json"] = "[1]"
        #expect(throws: DecodingError.self) { try CKRecordDecoder().decode(Item.self, from: record) }
    }

    @Test func aRowComesBackWithItsIDAndTag() throws {
        typealias Row = Database<Local>.Row
        let record = try CKRecordEncoder().encode(item, in: zone)
        let row = try CKRecordDecoder().decode(Row.self, from: record, in: "Work", schema: try JSONSchema(for: Item.self))
        #expect(row.id == Row.ID(type: "Item", id: "a/1", zone: "Work"))
        #expect(row.tag == record.systemFields.data)
        #expect(try row.json.map { try JSONDecoder().decode(Item.self, from: $0) } == item)

        let unnamed = CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: "share", zoneID: zone))
        #expect(throws: DecodingError.self) { try CKRecordDecoder().decode(Row.self, from: unnamed, in: "Work", schema: .object([])) }
    }
}
