import CloudKit
import Foundation
@testable import SwiftRecords
import Testing
import Versioning

/// The CloudKit property wrappers, which annotate the schema and leave the JSON as it is.
struct PropertyWrapperTests {
    struct Note: Codable, Equatable {
        @Indexed var title: String
        @Indexed var count: Int
        @Indexed var created: Date
        @Indexed var tags: [String]
        @Indexed var subtitle: String?
        @Encrypted var body: String
        @Encrypted var memo: String?
        var plain: String
    }

    let note = Note(title: "T", count: 1, created: Date(timeIntervalSinceReferenceDate: 0), tags: ["a"], subtitle: nil, body: "B", memo: nil, plain: "P")

    @Test func indexedChoosesEveryIndexItsTypeAllows() throws {
        let text = try JSONSchema(for: Note.self).description
        #expect(text.contains(#""title":{"type":"string","x-cloudkit":["queryable","searchable","sortable"]}"#))
        #expect(text.contains(#""count":{"type":"integer","x-cloudkit":["queryable","sortable"]}"#))
        #expect(text.contains(#""x-cloudkit":["queryable","sortable"]}"#), "A Date is queryable and sortable.")
        #expect(text.contains(#""tags":{"type":"array","items":{"type":"string"},"x-cloudkit":"queryable"}"#))
        #expect(text.contains(#""subtitle":{"type":"string","x-cloudkit":["queryable","searchable","sortable"]}"#), "An optional looks through to its value.")
        #expect(text.contains(#""plain":{"type":"string"}"#))
    }

    @Test func encryptedAnnotatesItsProperty() throws {
        let text = try JSONSchema(for: Note.self).description
        #expect(text.contains(#""body":{"type":"string","x-cloudkit":"encrypted"}"#))
        #expect(text.contains(#""memo":{"type":"string","x-cloudkit":"encrypted"}"#))
    }

    @Test func optionalsStayOptional() throws {
        let text = try JSONSchema(for: Note.self).description
        #expect(text.contains(#""required":["body","count","created","plain","tags","title"]"#))
    }

    @Test func theJSONIsUnchanged() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(note), as: UTF8.self)
        #expect(json == #"{"body":"B","count":1,"created":0,"plain":"P","tags":["a"],"title":"T"}"#, "A nil optional is left out.")
        #expect(try JSONDecoder().decode(Note.self, from: Data(json.utf8)) == note, "A missing optional decodes as nil.")

        var filled = note
        filled.subtitle = "S"
        filled.memo = "M"
        #expect(try JSONDecoder().decode(Note.self, from: encoder.encode(filled)) == filled)
    }

    @Test func aRecordKeepsTheWrappedValues() throws {
        let record = try CKRecordEncoder().encode(note, recordID: .init(recordName: "1"))
        #expect(record["title"] as? String == "T")
        #expect(record["body"] as? String == "B")
        #expect(record["subtitle"] == nil)
        #expect(try CKRecordDecoder().decode(Note.self, from: record) == note)
    }
}
