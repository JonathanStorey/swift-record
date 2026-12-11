public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

extension CKRecordDecoder {
    /// The snapshot `record` brings as `id`, with its system fields as the tag, and when it was modified: on the device
    /// that saved it, as its `modifiedField` holds, or else when CloudKit saved it.
    ///
    /// - Throws: whatever the base `decode` throws.
    public func decode<Server: SyncableServer>(_ record: CKRecord, as id: Database<Server>.Snapshot.ID, schema: JSONSchema) throws -> Database<Server>.Snapshot
    where Server.Tag == CKRecord.SystemFields {
        let modified: Date? = record[CKRecord.modifiedField] as? Date ?? record.modificationDate
        // Set by the server, not the value, so it never reaches the value's JSON.
        let copy = record.copy() as! CKRecord
        copy[CKRecord.modifiedField] = nil
        return Database<Server>.Snapshot(id: id, json: try decode(copy, schema: schema), tag: record.systemFields, modified: modified)
    }
}

extension CKRecord {
    /// The field holding when the value was last modified on the device that saved it, so the later edit wins where two
    /// devices changed one property. Its `SD_` prefix keeps it apart from a property's field.
    public static let modifiedField: CKRecord.FieldKey = "SD_modified"
}
