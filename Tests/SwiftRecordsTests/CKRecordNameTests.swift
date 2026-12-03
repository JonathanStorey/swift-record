import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Testing
import Versioning

/// The names CloudKit accepts for record types, records and zones, and what happens to one it refuses, run without a
/// CloudKit container or network.
struct CKRecordNameTests {
    struct Note: Codable, Identifiable {
        var id: String
        var title: String
    }

    /// A generic type, whose name `Box<Int>` CloudKit is not known to accept as a record type.
    struct Box<Value: Codable>: Codable, Identifiable {
        var id: String
        var value: Value
    }

    /// A type whose name starts with an underscore, as no record name may.
    struct _Draft: Codable, Identifiable {
        var id: String
    }

    @Test func aTypeCloudKitCanHoldKeepsItsSchema() throws {
        #expect(try JSONSchema(record: Note.self) == JSONSchema(for: Note.self))
    }

    @Test func aTypeNameCloudKitMayRefuseIsRefused() {
        #expect(throws: EncodingError.self) { try JSONSchema(record: Box<Int>.self) }
        #expect(throws: EncodingError.self) { try JSONSchema(record: _Draft.self) }
    }

    @Test func aTypeARecordCannotHoldIsRefused() {
        #expect(throws: EncodingError.self) { try JSONSchema(record: CKRecordParentTests.Collage.self) }
        #expect(throws: EncodingError.self) { try JSONSchema(record: CKRecordParentTests.Slideshow.self) }
        #expect(throws: EncodingError.self) { try JSONSchema(record: CKRecordAssetTests.Album.self) }
    }

    @Test func namesFollowCloudKitsRules() {
        #expect(CKRecord.ID.accepts(name: #"Note:"42""#))
        #expect(!CKRecord.ID.accepts(name: #"Note:"café""#))
        #expect(!CKRecord.ID.accepts(name: "_Draft:1"))
        #expect(!CKRecord.ID.accepts(name: String(repeating: "a", count: 256)))
        #expect(CKRecordZone.ID.accepts(name: "Work"))
        #expect(CKRecordZone.ID.accepts(name: CKRecordZone.ID.defaultZoneName))
        #expect(!CKRecordZone.ID.accepts(name: "Café"))
        #expect(!CKRecordZone.ID.accepts(name: ""))
    }

    @Test func anotherUsersDefaultZoneKeepsItsName() {
        #expect(CKRecordServer.ZoneID(name: "SwiftDatabase", owner: "_abc").name == "SwiftDatabase")
    }

    #if os(macOS)
    @Test func aRecordNameCloudKitRefusesStopsADebugBuild() async {
        await #expect(processExitsWith: .failure) {
            let recordID = CKRecord.ID(recordName: #"Note:"café""#)
            _ = try? CKRecordEncoder().encode(Data(#"{"id":"café"}"#.utf8), recordType: "Note", recordID: recordID, schema: .object([]))
        }
    }

    @Test func aZoneNameCloudKitRefusesStopsADebugBuild() async {
        await #expect(processExitsWith: .failure) { _ = CKRecordServer.ZoneID(name: "Café") }
        await #expect(processExitsWith: .failure) { _ = CKRecordServer.ZoneID(name: "SwiftDatabase") }
    }
    #endif
}
