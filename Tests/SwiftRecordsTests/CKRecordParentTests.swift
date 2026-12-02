import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing

/// A `@Reference` marked `.parent`, which also sets the record's `parent`, run without a CloudKit container or
/// network.
struct CKRecordParentTests {
    struct Album: Codable, Identifiable {
        var id: String
    }

    struct Photo: Codable, Identifiable {
        var id: String
        @Reference(to: Album.self, .parent) var albumID: Album.ID?
    }

    /// Two parents, which CloudKit cannot hold.
    struct Collage: Codable, Identifiable {
        var id: String
        @Reference(to: Album.self, .parent) var albumID: Album.ID?
        @Reference(to: Album.self, .parent) var coverID: Album.ID?
    }

    /// A list marked as a parent, which CloudKit cannot hold.
    struct Slideshow: Codable, Identifiable {
        var id: String
        @References(to: Album.self, .parent) var albumIDs: [Album.ID]
    }

    let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)

    /// A photo in album `A1`, which only decoding can make.
    func photo() throws -> Photo {
        try JSONDecoder().decode(Photo.self, from: Data(#"{"albumID":"A1","id":"1"}"#.utf8))
    }

    @Test func aParentReferenceSetsTheRecordsParent() throws {
        let record = try CKRecordEncoder().encode(photo(), in: zone)
        let album = CKRecord.ID(recordName: #"Album:"A1""#, zoneID: zone)
        #expect(record.parent?.recordID == album)
        #expect(record.parent?.action == CKRecord.ReferenceAction.none, "CloudKit's parent never deletes.")
        #expect((record["albumID"] as? CKRecord.Reference)?.recordID == album, "The field stays, so it decodes back.")
    }

    @Test func aParentReferenceRoundTrips() throws {
        let decoded = try CKRecordDecoder().decode(Photo.self, from: CKRecordEncoder().encode(photo(), in: zone))
        #expect(decoded.albumID == "A1")
    }

    @Test func aValueWithoutItsParentHasNone() throws {
        #expect(try CKRecordEncoder().encode(Photo(id: "1"), in: zone).parent == nil)
    }

    @Test func encodingOverSystemFieldsClearsARemovedParent() throws {
        let base = try CKRecordEncoder().encode(photo(), in: zone)
        let edited = try CKRecordEncoder().encode(Photo(id: "1"), systemFields: base.systemFields)
        #expect(edited.parent == nil)
        #expect(edited["albumID"] == nil)
    }

    @Test func twoParentsThrow() {
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(Collage(id: "1"), in: zone) }
    }

    @Test func aListMarkedAsAParentThrows() {
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(Slideshow(id: "1"), in: zone) }
    }
}
