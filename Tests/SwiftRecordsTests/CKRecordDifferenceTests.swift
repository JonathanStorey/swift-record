import CloudKit
import Foundation
@testable import SwiftRecords
import Testing

/// Comparing records, which runs without a CloudKit container or network.
struct CKRecordDifferenceTests {
    struct Note: Codable, Identifiable {
        var id: String
        var title: String
        var tags: [String]
        var note: String?
    }

    @Test func onlyChangedKeysAreSet() throws {
        let encoder = CKRecordEncoder()
        let base = try encoder.encode(Note(id: "1", title: "A", tags: ["x"], note: "n"))
        let fields = base.systemFields
        let edited = try encoder.encode(Note(id: "1", title: "B", tags: ["x"], note: nil), systemFields: fields)
        let difference = edited.difference(from: base)
        #expect(difference.recordID == base.recordID)
        #expect(Set(difference.changedKeys()) == ["title", "note"])
        #expect(difference["title"] as? String == "B")
        #expect(difference["note"] == nil)
    }

    @Test func equalRecordsHaveNoDifference() throws {
        let note = Note(id: "1", title: "A", tags: ["x", "y"], note: nil)
        let base = try CKRecordEncoder().encode(note)
        let same = try CKRecordEncoder().encode(note, systemFields: base.systemFields)
        #expect(same.difference(from: base).changedKeys().isEmpty)
    }
}
