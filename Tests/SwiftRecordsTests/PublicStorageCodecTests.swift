import CloudKit
import Foundation
@testable import SwiftRecords
import Testing

struct PublicStorageCodecTests {
    private struct Detail: Codable, Equatable {
        let title: String
    }

    private struct Like: Codable, Equatable {
        let count: Int
        let created: Date
        let tags: [String]
        let bytes: Data
        let detail: Detail
        let history: [Detail]
        let total: UInt64
        var note: String?

        enum CodingKeys: String, CodingKey {
            case count, created, tags, bytes, history, total, note
            case detail = "descriptionData"
        }
    }

    private struct Box<Value: Codable>: Codable {
        let value: Value
    }

    @Test func nativeAndJSONFieldsUseTheirOwnCodingKeys() throws {
        let value = Like(count: 4, created: Date(timeIntervalSinceReferenceDate: 123), tags: ["one"],
                         bytes: Data(#"{"title":"raw bytes"}"#.utf8), detail: Detail(title: "nested"),
                         history: [], total: UInt64.max, note: "remove me")
        let record = try CKEncoder().encode(value, recordID: CKRecord.ID(recordName: "like"))

        #expect(record.recordType == "Like")
        #expect(record["count"] as? Int64 == Int64(value.count))
        #expect(record["created"] as? Date == value.created)
        #expect(record["tags"] as? [String] == value.tags)
        #expect(record["bytes"] as? Data == value.bytes)
        #expect(record["descriptionData"] as? Data == Data(#"{"title":"nested"}"#.utf8))
        #expect(record["history"] as? Data == Data("[]".utf8))
        #expect(record["total"] as? Data == Data(String(UInt64.max).utf8))
        #expect(record["json"] == nil)
        record["futureBytes"] = Data([0xFF]) as NSData
        #expect(try CKDecoder().decode(Like.self, from: record) == value)

        var updated = value
        updated.note = nil
        try CKEncoder().encode(updated, into: record)
        #expect(record["note"] == nil)
        #expect(try CKDecoder().decode(Like.self, from: record) == updated)
    }

    @Test func genericRecordNamesThrow() {
        #expect(throws: EncodingError.self) {
            try CKEncoder().encode(Box(value: 1), recordID: CKRecord.ID(recordName: "box"))
        }
    }

    @Test func invalidStringsThrowBeforeCreatingRecordIDs() throws {
        let encoder = CKEncoder()
        for invalid in ["", "_hidden", "café", String(repeating: "a", count: 256)] {
            #expect(throws: EncodingError.self) {
                try encoder.encode(Detail(title: "test"), recordName: invalid)
            }
        }
        let name = "1:" + String(repeating: "a", count: 253)
        let record = try encoder.encode(Detail(title: "test"), recordName: name)
        #expect(record.recordID.recordName == name)
    }

    @Test func encryptedFieldsAreRejected() {
        struct PrivateValue: Codable {
            @Encrypted var secret: String
        }

        #expect(throws: EncodingError.self) {
            try CKEncoder().encode(PrivateValue(secret: "private"), recordID: CKRecord.ID(recordName: "private"))
        }
    }
}
