import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// Encoding a database snapshot, which runs without a CloudKit container or network.
struct CKRecordEncoderDatabaseTests {
    struct Note: Codable, Identifiable { var id: String; var title: String }

    typealias Snapshot = Database<RecordCloud>.Snapshot

    let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)

    func schema() throws -> JSONSchema { try JSONSchema(for: Note.self) }

    func row(tag: CKRecord.SystemFields? = nil, json: Data? = nil, modified: Date? = nil) throws -> Snapshot {
        Snapshot(id: Snapshot.ID(type: "Note", id: "a/1", zone: .default), json: try json ?? JSONEncoder().encode(Note(id: "a/1", title: "T")), tag: tag, modified: modified)
    }

    @Test func aRowWithoutATagIsANewRecordNamedForItsID() throws {
        let record = try CKRecordEncoder().encode(try row(), in: zone, schema: try schema())
        #expect(record.recordType == "Note")
        #expect(record.recordID == CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone))
        #expect(record["title"] as? String == "T")
    }

    @Test func aRowWithATagRestoresTheRecordCloudKitHas() throws {
        let server = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone))
        let record = try CKRecordEncoder().encode(try row(tag: server.systemFields), in: zone, schema: try schema())
        #expect(record.recordID == server.recordID)
        #expect(record["title"] as? String == "T", "A snapshot without a patch sets every key.")
    }

    @Test func aTagForAnotherRecordMakesANewOneNamedForTheRow() throws {
        let other = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "held", zoneID: zone))
        let record = try CKRecordEncoder().encode(try row(tag: other.systemFields), in: zone, schema: try schema())
        #expect(record.recordID == CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone), "The tag is ignored, and CloudKit answers with the record it has.")
        let otherType = CKRecord(recordType: "Folder", recordID: CKRecord.ID(recordName: #"Note:"a/1""#, zoneID: zone))
        #expect(try CKRecordEncoder().encode(try row(tag: otherType.systemFields), in: zone, schema: try schema()).recordType == "Note")
    }

    @Test func theRecordCarriesWhenTheValueWasModified() throws {
        let modified = Date(timeIntervalSinceReferenceDate: 1_000)
        let record = try CKRecordEncoder().encode(try row(modified: modified), in: zone, schema: try schema())
        #expect(record[CKRecord.modifiedField] as? Date == modified)
        let snapshot: Snapshot = try CKRecordDecoder().decode(record, as: try row().id, schema: try schema())
        #expect(snapshot.modified == modified)
        #expect(!String(decoding: try #require(snapshot.json), as: UTF8.self).contains("SD_"), "The field never reaches the value.")
    }

    @Test func aRemovalThrows() {
        let removal = Snapshot(id: Snapshot.ID(type: "Note", id: "1", zone: .default), json: nil, tag: nil)
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(removal, in: zone, schema: try schema()) }
    }
}
