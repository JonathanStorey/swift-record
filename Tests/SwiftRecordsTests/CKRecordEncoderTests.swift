import CloudKit
import Foundation
@testable import SwiftRecords
import Testing
import Versioning

/// The encoder's record mapping, which runs without a CloudKit container or network.
struct CKRecordEncoderTests {
    struct Inner: Codable, Equatable { var a: Int }

    struct Item: Codable, Equatable {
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
        var note: String?
        var inner: Inner
    }

    let item = Item(
        id: "42", title: "A", count: 3, ratio: 0.5, isOn: true, created: Date(timeIntervalSinceReferenceDate: 812_345_678.25),
        price: Decimal(string: "0.1")!, photo: Data([0, 1, 254, 255]), link: URL(string: "https://example.com/a")!,
        tags: ["x", "y"], scores: [7], note: "n", inner: Inner(a: 1)
    )
    let recordID = CKRecord.ID(recordName: "42")

    func schema() throws -> JSONSchema { try JSONSchema(for: Item.self) }

    /// A new record of `item`, written by `encoder`.
    func record(_ encoder: CKRecordEncoder = CKRecordEncoder()) throws -> CKRecord {
        try encoder.encode(try JSONEncoder().encode(item), recordType: "Item", recordID: recordID, schema: try schema())
    }

    @Test func aNewRecordHasItsTypeAndName() throws {
        let record = try record()
        #expect(record.recordType == "Item")
        #expect(record.recordID == recordID)
    }

    @Test func declaredKeysBecomeFieldsOfTheirNearestType() throws {
        let record = try record()
        #expect(record["id"] as? String == "42")
        #expect(record["title"] as? String == "A")
        #expect(record["count"] as? Int64 == 3)
        #expect(record["ratio"] as? Double == 0.5)
        #expect(record["isOn"] as? Int64 == 1)
        #expect(record["created"] as? Double == 812_345_678.25, "Seconds since 2001, as JSONEncoder writes it.")
        #expect(record["price"] as? String == "0.1", "A Decimal keeps its exact text.")
        #expect(record["photo"] as? Data == Data([0, 1, 254, 255]))
        #expect(record["link"] as? String == "https://example.com/a")
        #expect(record["tags"] as? [String] == ["x", "y"])
        #expect(record["scores"] as? [Int64] == [7])
        #expect(record["note"] as? String == "n")
        #expect(record["json"] as? String == #"{"inner":{"a":1}}"#, "A nested object has no field type.")
    }

    @Test func timestampWritesADateField() throws {
        var encoder = CKRecordEncoder()
        encoder.dateEncodingStrategy = .timestamp
        #expect(try record(encoder)["created"] as? Date == Date(timeIntervalSinceReferenceDate: 812_345_678.25))
    }

    @Test func doubleWritesADecimalAsADouble() throws {
        var encoder = CKRecordEncoder()
        encoder.decimalEncodingStrategy = .double
        #expect(try record(encoder)["price"] as? Double == 0.1)
    }

    @Test func keysWithoutAFieldGoInJSON() throws {
        let json = Data(#"{"id":"42","title":"A","extra":true,"_hidden":1,"recordName":"x","json":"y"}"#.utf8)
        let record = try CKRecordEncoder().encode(json, recordType: "Item", recordID: recordID, schema: try schema())
        #expect(record["extra"] == nil)
        #expect(record["title"] as? String == "A")
        #expect(record["json"] as? String == #"{"_hidden":1,"extra":true,"json":"y","recordName":"x"}"#)

        let undeclared = try CKRecordEncoder().encode(json, recordType: "Item", recordID: recordID, schema: .object([]))
        #expect(undeclared["title"] == nil)
        #expect(undeclared["json"] as? String == #"{"_hidden":1,"extra":true,"id":"42","json":"y","recordName":"x","title":"A"}"#)
    }

    @Test func anIntegerBeyondInt64GoesInJSON() throws {
        struct Big: Codable { var id: String; var size: UInt64 }
        let json = try JSONEncoder().encode(Big(id: "1", size: .max))
        let record = try CKRecordEncoder().encode(json, recordType: "Big", recordID: recordID, schema: try JSONSchema(for: Big.self))
        #expect(record["size"] == nil)
        #expect(record["json"] as? String == #"{"size":18446744073709551615}"#)
    }

    @Test func noJSONFieldWhenEveryKeyHasAField() throws {
        struct Flat: Codable { var id: String }
        let json = try JSONEncoder().encode(Flat(id: "1"))
        let record = try CKRecordEncoder().encode(json, recordType: "Flat", recordID: recordID, schema: try JSONSchema(for: Flat.self))
        #expect(Set(record.changedKeys()) == ["id"])
    }

    @Test func systemFieldsRestoreTheRecordCloudKitHas() throws {
        let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)
        let server = CKRecord(recordType: "Item", recordID: CKRecord.ID(recordName: "42", zoneID: zone))
        let record = try CKRecordEncoder().encode(try JSONEncoder().encode(item), systemFields: server.systemFields, schema: try schema())
        #expect(record.recordID == server.recordID)
        #expect(record.recordType == "Item")
        #expect(record["title"] as? String == "A")
    }

    @Test func invalidInputThrows() throws {
        let encoder = CKRecordEncoder(), schema = try schema()
        #expect(throws: DecodingError.self) {
            try encoder.encode(Data("not json".utf8), recordType: "Item", recordID: recordID, schema: schema)
        }
        #expect(throws: EncodingError.self) {
            try encoder.encode(Data("[1]".utf8), recordType: "Item", recordID: recordID, schema: schema)
        }
    }

    @Test func aValueNamesItsRecordTypeFromItsType() throws {
        let record = try CKRecordEncoder().encode(item, recordID: recordID)
        #expect(record.recordType == "Item")
        #expect(record.recordID == recordID)
        #expect(record["title"] as? String == "A")
    }

    @Test func anIdentifiableValueNamesItsRecordFromItsID() throws {
        struct Pair: Hashable, Codable { var b: Int; var a: Int }
        struct Keyed: Codable, Identifiable { var id: Pair; var title: String }
        let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)
        let record = try CKRecordEncoder().encode(Keyed(id: Pair(b: 2, a: 1), title: "A"), in: zone)
        #expect(record.recordType == "Keyed")
        #expect(record.recordID == CKRecord.ID(recordName: #"Keyed:{"a":1,"b":2}"#, zoneID: zone), "The ID is JSON with sorted keys.")
    }

    @Test func aValueChecksTheTypeOfItsSystemFields() throws {
        let item = CKRecord(recordType: "Item", recordID: recordID)
        #expect(try CKRecordEncoder().encode(self.item, systemFields: item.systemFields)["title"] as? String == "A")
        let other = CKRecord(recordType: "Other", recordID: recordID)
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(self.item, systemFields: other.systemFields) }
    }

    @Test func aValueWithoutANameThrows() {
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode([1, 2], recordID: recordID) }
    }

    @Test func systemFieldsCheckTheirArchive() throws {
        #expect(CKRecord.SystemFields(Data([1, 2, 3])) == nil)
        let server = CKRecord(recordType: "Item", recordID: recordID)
        let fields = try #require(CKRecord.SystemFields(server.systemFields.data))
        #expect(CKRecord(systemFields: fields).recordID == recordID)
        let stored = try JSONDecoder().decode(CKRecord.SystemFields.self, from: JSONEncoder().encode(fields))
        #expect(stored == fields)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(CKRecord.SystemFields.self, from: Data(#""AQID""#.utf8)) }
    }
}
