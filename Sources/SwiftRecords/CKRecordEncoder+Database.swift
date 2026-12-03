public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

extension CKRecordEncoder {
    /// The record that saves `row` in `zoneID`: restored from the row's `tag` when it has one, which CloudKit updates,
    /// and otherwise a new record named for `row.id`, which CloudKit creates.
    ///
    /// - Throws: `EncodingError.invalidValue` when `row` is a removal, which has no record to send, or its tag is not
    ///   a record's system fields, and whatever the base `encode` throws.
    public func encode<Server: SyncableServer>(_ row: Database<Server>.Row, in zoneID: CKRecordZone.ID = CKRecordZone.default().zoneID, schema: JSONSchema) throws -> CKRecord {
        guard let json = row.json else {
            throw EncodingError.invalidValue(row.id.type, EncodingError.Context(codingPath: [], debugDescription: "A removal has no record to send."))
        }
        if let tag = row.tag {
            guard let systemFields = CKRecord.SystemFields(tag) else {
                throw EncodingError.invalidValue(tag, EncodingError.Context(codingPath: [], debugDescription: "The row's tag is not a record's system fields."))
            }
            return try encode(json, systemFields: systemFields, schema: schema)
        }
        let recordID = try CKRecord.ID(type: row.id.type, id: row.id.id, zoneID: zoneID)
        return try encode(json, recordType: row.id.type, recordID: recordID, schema: schema)
    }
}
