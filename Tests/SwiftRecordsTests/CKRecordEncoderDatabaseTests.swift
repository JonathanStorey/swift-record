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
        let server = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone))
        let record = try CKRecordEncoder().encode(try row(tag: server.systemFields.data), in: zone, schema: try schema())
        #expect(record.recordID == server.recordID)
        #expect(record["title"] as? String == "T", "A row without a revert sets every key.")
    }

    @Test func aTagForAnotherRecordMakesANewOneNamedForTheRow() throws {
        let other = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "held", zoneID: zone))
        let record = try CKRecordEncoder().encode(try row(tag: other.systemFields.data), in: zone, schema: try schema())
        #expect(record.recordID == CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone), "The tag is ignored, and CloudKit answers with the record it has.")
        let otherType = CKRecord(recordType: "Folder", recordID: CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone))
        #expect(try CKRecordEncoder().encode(try row(tag: otherType.systemFields.data), in: zone, schema: try schema()).recordType == "Note")
    }

    @Test func aTagThatIsNotSystemFieldsMakesANewRecord() throws {
        let record = try CKRecordEncoder().encode(try row(tag: Data([1, 2, 3])), in: zone, schema: try schema())
        #expect(record.recordID == CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone))
        #expect(record["title"] as? String == "T")
    }

    @Test func aRemovalThrows() {
        let removal = Row(id: Row.ID(type: "Note", id: "1", zone: nil), json: nil, tag: nil)
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(removal, schema: try schema()) }
    }
}
