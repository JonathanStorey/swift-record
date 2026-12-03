public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

extension CKRecordEncoder {
    /// The record that saves `row` in `zoneID`, named `<type>:<id as JSON>`.
    ///
    /// A row whose `tag` holds the system fields of that same record restores it, which CloudKit updates. When the
    /// row also has a `revert`, as a pending row does, only the top-level keys the `revert` names are set or cleared,
    /// so CloudKit sends only what changed, keeps what another device changed since, and uploads an unchanged asset
    /// only once. Any other row is a new record, which CloudKit creates, or refuses with `serverRecordChanged` when
    /// it already has one, whose system fields then make a tag that works.
    ///
    /// - Throws: `EncodingError.invalidValue` when `row` is a removal, which has no record to send, and whatever the
    ///   base `encode` throws.
    public func encode<Server: SyncableServer>(_ row: Database<Server>.Row, in zoneID: CKRecordZone.ID = CKRecordZone.default().zoneID, schema: JSONSchema) throws -> CKRecord {
        guard let json = row.json else {
            throw EncodingError.invalidValue(row.id.type, EncodingError.Context(codingPath: [], debugDescription: "A removal has no record to send."))
        }
        let recordID = try CKRecord.ID(type: row.id.type, id: row.id.id, zoneID: zoneID)
        guard let restored = row.tag.flatMap(CKRecord.SystemFields.init).map(CKRecord.init(systemFields:)),
              restored.recordID == recordID, restored.recordType == row.id.type
        else {
            return try encode(json, recordType: row.id.type, recordID: recordID, schema: schema)
        }
        return try encode(json, into: restored, schema: schema, clearing: true, only: row.revert?.keys)
    }
}

private extension JSONDifference {
    /// The top-level keys the difference changes, or `nil` when it changes the whole value, such as one never synced.
    var keys: Set<String>? {
        var keys: Set<String> = []
        for change in self {
            switch change {
            case .insert(let path, _, _), .remove(let path, _, _):
                guard case .key(let key)? = path.first else { return nil }
                keys.insert(key)
            }
        }
        return keys
    }
}
