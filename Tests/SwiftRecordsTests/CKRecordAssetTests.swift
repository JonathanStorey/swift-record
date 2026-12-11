import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// `@Asset` properties sent as `CKAsset` fields and read back, which runs without a CloudKit container or network.
struct CKRecordAssetTests {
    struct Picture: RawRepresentable, Codable, Equatable {
        var rawValue: Data
    }

    struct Photo: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        @Asset var image: Data? = nil
        @Asset var thumbnail: Data? = nil
        @Asset var picture: Picture? = nil
    }

    struct Inner: Codable {
        @Asset var image: Data? = nil
    }

    /// An asset inside a nested object, which CloudKit cannot hold as a file.
    struct Album: Codable, Identifiable {
        var id: String
        var cover: Inner
    }

    /// An asset inside an array, which CloudKit cannot hold as a file.
    struct Gallery: Codable, Identifiable {
        var id: String
        var images: [Asset<Data>]
    }

    typealias Snapshot = Database<RecordCloud>.Snapshot

    let bytes = Data("hello".utf8)
    let zone = CKRecordZone.ID(zoneName: "Work", ownerName: CKCurrentUserDefaultName)

    var photo: Photo {
        Photo(id: "1", title: "T", image: bytes, picture: Picture(rawValue: Data("raw".utf8)))
    }

    @Test func anAssetIsACKAssetOfItsFile() throws {
        let photo = photo
        let record = try CKRecordEncoder().encode(photo, in: zone)
        let asset = try #require(record["image"] as? CKAsset)
        #expect(asset.fileURL == photo.$image)
        #expect(try Data(contentsOf: #require(asset.fileURL)) == bytes)
        #expect((record["picture"] as? CKAsset)?.fileURL == photo.$picture)
        #expect(record["thumbnail"] == nil, "A nil asset has no field.")
        #expect(record["json"] == nil, "An asset is a field of its own, not part of the json field.")
    }

    @Test func aValueRoundTrips() throws {
        let photo = photo
        let record = try CKRecordEncoder().encode(photo, in: zone)
        let decoded = try CKRecordDecoder().decode(Photo.self, from: record)
        #expect(decoded == photo)
        #expect(decoded.$image == photo.$image)
        #expect(decoded.image == bytes)
        #expect(decoded.picture == Picture(rawValue: Data("raw".utf8)))
        #expect(decoded.thumbnail == nil)
    }

    @Test func aSnapshotRoundTrips() throws {
        let photo = photo
        let schema = try JSONSchema(for: Photo.self)
        let snapshot = Snapshot(id: Snapshot.ID(type: "Photo", id: "1", zone: .default), json: try JSONEncoder().encode(photo), tag: nil)
        let record = try CKRecordEncoder().encode(snapshot, in: zone, schema: schema)
        #expect((record["image"] as? CKAsset)?.fileURL == photo.$image)

        let decoded: Snapshot = try CKRecordDecoder().decode(record, as: snapshot.id, schema: schema)
        #expect(decoded.id == snapshot.id)
        let json = try #require(decoded.json)
        #expect(try JSONDecoder().decode(Photo.self, from: json) == photo)
        #expect(try JSONDecoder().decode(Photo.self, from: json).image == bytes)
    }

    @Test func aRecordFromCloudKitReadsTheFileItDownloaded() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("downloaded".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let record = CKRecord(recordType: "Photo", recordID: CKRecord.ID(recordName: #"Photo:"2""#, zoneID: zone))
        record["id"] = "2" as NSString
        record["title"] = "U" as NSString
        record["image"] = CKAsset(fileURL: file)
        let decoded = try CKRecordDecoder().decode(Photo.self, from: record)
        #expect(decoded.$image == file)
        #expect(decoded.image == Data("downloaded".utf8))
    }

    @Test func aNestedAssetThrows() {
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(Album(id: "1", cover: Inner(image: bytes)), in: zone) }
        #expect(throws: EncodingError.self) { try CKRecordEncoder().encode(Gallery(id: "1", images: [Asset(wrappedValue: bytes)]), in: zone) }
    }
}
