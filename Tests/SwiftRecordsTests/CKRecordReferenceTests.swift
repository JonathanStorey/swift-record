import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// `@Reference` properties sent as `CKRecord.Reference` fields and read back, which runs without a CloudKit container
/// or network.
struct CKRecordReferenceTests {
    struct Folder: Codable, Identifiable {
        var id: String
    }

    struct Project: Codable, Identifiable {
        var id: UUID
    }

    struct Page: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        @Reference(to: Folder.self) var folderID: Folder.ID?
        @Reference(to: Project.self, .deleteSelf) var projectID: Project.ID?
    }

    struct Shelf: Codable {
        @Reference(to: Folder.self) var folderID: Folder.ID?
    }

    /// A reference inside a nested object, which CloudKit cannot hold as a reference.
    struct Library: Codable, Identifiable {
        var id: String
        var shelf: Shelf
    }

    typealias Row = Database<Local>.Row

    let project = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00CF4FC964FF")!
    let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)

    var json: Data {
        Data(#"{"folderID":"F1","id":"1","projectID":"\#(project.uuidString)","title":"T"}"#.utf8)
    }

    /// A page holding references, which only decoding can make.
    func page() throws -> Page {
        try JSONDecoder().decode(Page.self, from: json)
    }

    @Test func aReferenceIsACKReferenceToItsTargetsRecordInTheSameZone() throws {
        let record = try CKRecordEncoder().encode(page(), in: zone)
        let folder = try #require(record["folderID"] as? CKRecord.Reference)
        #expect(folder.recordID == CKRecord.ID(recordName: #"Folder:"F1""#, zoneID: zone))
        #expect(folder.action == .none)
        let project = try #require(record["projectID"] as? CKRecord.Reference)
        #expect(project.recordID == CKRecord.ID(recordName: #"Project:"\#(self.project.uuidString)""#, zoneID: zone))
        #expect(project.action == .deleteSelf)
        #expect(record["json"] == nil, "A reference is a field of its own, not part of the json field.")
    }

    @Test func aNilReferenceHasNoField() throws {
        let record = try CKRecordEncoder().encode(Page(id: "1", title: "T"), in: zone)
        #expect(record["folderID"] == nil)
        #expect(record["projectID"] == nil)
        #expect(try CKRecordDecoder().decode(Page.self, from: record) == Page(id: "1", title: "T"))
    }

    @Test func aValueRoundTrips() throws {
        let page = try page()
        let decoded = try CKRecordDecoder().decode(Page.self, from: CKRecordEncoder().encode(page, in: zone))
        #expect(decoded == page)
        #expect(decoded.folderID == "F1")
        #expect(decoded.projectID == project)
    }

    @Test func aRowRoundTrips() throws {
        let schema = try JSONSchema(for: Page.self)
        let row = Row(id: Row.ID(type: "Page", id: "1", zone: nil), json: json, tag: nil)
        let record = try CKRecordEncoder().encode(row, in: zone, schema: schema)
        #expect((record["folderID"] as? CKRecord.Reference)?.recordID.zoneID == zone)

        let decoded = try CKRecordDecoder().decode(Row.self, from: record, in: nil, schema: schema)
        #expect(decoded.id == row.id)
        #expect(try JSONDecoder().decode(Page.self, from: #require(decoded.json)) == page())
    }

    @Test func aReferenceToAnotherTypeIsNotRead() throws {
        let record = try CKRecordEncoder().encode(page(), in: zone)
        record["folderID"] = CKRecord.Reference(recordID: CKRecord.ID(recordName: #"Other:"F1""#, zoneID: zone), action: .none)
        #expect(try CKRecordDecoder().decode(Page.self, from: record).folderID == nil)
    }

    @Test func aNestedReferenceThrows() {
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(Library(id: "1", shelf: Shelf()), in: zone) }
    }
}
