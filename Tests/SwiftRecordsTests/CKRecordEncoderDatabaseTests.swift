import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// Encoding a database row, which runs without a CloudKit container or network.
struct CKRecordEncoderDatabaseTests {
    struct Note: Codable, Identifiable { var id: String; var title: String }

    typealias Row = Database<Local>.Row

    let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)

    func schema() throws -> JSONSchema { try JSONSchema(for: Note.self) }

    func row(tag: Data? = nil, json: Data? = nil) throws -> Row {
        Row(id: Row.ID(type: "Note", id: "a/1", zone: nil), json: try json ?? JSONEncoder().encode(Note(id: "a/1", title: "T")), tag: tag)
    }

    @Test func aRowWithoutATagIsANewRecordNamedForItsID() throws {
        let record = try CKRecordEncoder().encode(try row(), in: zone, schema: try schema())
        #expect(record.recordType == "Note")
        #expect(record.recordID == CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone))
        #expect(record["title"] as? String == "T")
    }

    @Test func aRowWithATagRestoresTheRecordCloudKitHas() throws {
        let server = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "held", zoneID: zone))
        let record = try CKRecordEncoder().encode(try row(tag: server.systemFields), schema: try schema())
        #expect(record.recordID == server.recordID, "The tag wins over the row's ID and the zone.")
        #expect(record["title"] as? String == "T")
    }

    @Test func anObjectIDIsNamedWithSortedKeys() {
        struct Key: Hashable, Codable { var b: Int; var a: Int }
        let id = CKRecord.ID(Row.ID(type: "Pair", id: Key(b: 2, a: 1), zone: nil), zoneID: zone)
        #expect(id.recordName == #"Pair:{"a":1,"b":2}"#)
    }

    @Test func aRemovalThrows() {
        let removal = Row(id: Row.ID(type: "Note", id: "1", zone: nil), json: nil, tag: nil)
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(removal, schema: try schema()) }
    }
}
