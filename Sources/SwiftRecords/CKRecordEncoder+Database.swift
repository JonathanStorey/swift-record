public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

extension CKRecordEncoder {
    /// The record that saves `row` in `zoneID`: restored from the row's `tag` when it has one, which CloudKit updates,
    /// and otherwise a new record named for `row.id`, which CloudKit creates.
    ///
    /// - Throws: `EncodingError.invalidValue` when `row` is a removal, which has no record to send, and whatever the
    ///   base `encode` throws.
    public func encode<Server: SyncableServer>(_ row: Database<Server>.Row, in zoneID: CKRecordZone.ID = CKRecordZone.default().zoneID, schema: JSONSchema) throws -> CKRecord {
        guard let json = row.json else {
            throw EncodingError.invalidValue(row.id.type, EncodingError.Context(codingPath: [], debugDescription: "A removal has no record to send."))
        }
        if let tag = row.tag {
            return try encode(json, systemFields: tag, schema: schema)
        }
        return try encode(json, recordType: row.id.type, recordID: CKRecord.ID(row.id, zoneID: zoneID), schema: schema)
    }
}

extension CKRecord.ID {
    /// The ID of the record that holds the value `id` names, in `zoneID`, named `<type>:<id as JSON>` with sorted
    /// keys, since record names are unique across every record type in a zone.
    convenience init<Server: SyncableServer>(_ id: Database<Server>.Row.ID, zoneID: CKRecordZone.ID) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(id.id)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        self.init(recordName: "\(id.type):\(json)", zoneID: zoneID)
    }
}
