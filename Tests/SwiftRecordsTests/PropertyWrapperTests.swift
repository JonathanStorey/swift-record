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
        #expect(record["subtitle"] == nil)
        #expect(record.encryptedValues["body"] as? String == "B", "An encrypted field goes in encryptedValues.")
        #expect(try CKRecordDecoder().decode(Note.self, from: record) == note)
    }

    @Test func anEncryptedOptionalIsSetAndClearedInEncryptedValues() throws {
        var filled = note
        filled.memo = "M"
        let encoder = CKRecordEncoder()
        let base = try encoder.encode(filled, recordID: .init(recordName: "1"))
        #expect(base.encryptedValues["memo"] as? String == "M")
        let cleared = try encoder.encode(note, systemFields: base.systemFields)
        #expect(cleared.encryptedValues["memo"] == nil)
        #expect(cleared.encryptedValues.changedKeys().contains("memo"), "Saving sends the removal.")
        #expect(try CKRecordDecoder().decode(Note.self, from: cleared) == note)
    }

    @Test func onlyChangedEncryptedKeysAreInTheDifference() throws {
        var edited = note
        edited.body = "C"
        let encoder = CKRecordEncoder()
        let base = try encoder.encode(note, recordID: .init(recordName: "1"))
        let difference = try encoder.encode(edited, systemFields: base.systemFields).difference(from: base)
        #expect(difference.encryptedValues["body"] as? String == "C")
        #expect(Set(difference.encryptedValues.allKeys()) == ["body"])
    }

    struct Inner: Codable { var text: String }
    struct SecretObject: Codable { @Encrypted var inner: Inner }
    struct SecretDictionary: Codable { @Encrypted var scores: [String: Int] }
    struct Card: Codable { @Encrypted var text: String }
    struct Deck: Codable { var cards: [Card] }

    @Test func anEncryptedValueTheJSONFieldWouldHoldThrows() {
        for type in [SecretObject.self, SecretDictionary.self, Deck.self] as [any Codable.Type] {
            #expect(throws: EncodingError.self, "\(type)") { try JSONSchema(record: type) }
        }
        #expect(throws: Never.self) { try JSONSchema(record: Note.self) }
    }

    struct Size: Codable { @Encrypted var bytes: UInt64 }

    @Test func anEncryptedValueWithoutAFieldTypeThrows() throws {
        let record = try CKRecordEncoder().encode(Size(bytes: 1), recordID: .init(recordName: "1"))
        #expect(record.encryptedValues["bytes"] as? Int64 == 1)
        #expect(throws: EncodingError.self, "Beyond Int64, it would go in the plain json field.") {
            try CKRecordEncoder().encode(Size(bytes: .max), recordID: .init(recordName: "1"))
        }
    }
}
