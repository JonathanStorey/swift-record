public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

extension CKRecordEncoder {
    /// The record that saves `snapshot` in `zoneID`, named `<type>:<id as JSON>`.
    ///
    /// A snapshot whose `tag` holds the system fields of that same record restores it, which CloudKit updates. When the
    /// snapshot also has a `patch`, as a pending one does, only the top-level keys the patch names are set or cleared,
    /// so CloudKit sends only what changed, keeps what another device changed since, and uploads an unchanged asset
    /// only once. Any other snapshot is a new record, which CloudKit creates, or refuses with `serverRecordChanged`
    /// when it already has one, whose system fields then make a tag that works.
    ///
    /// The record's `modifiedField` holds when the value was last modified here, which `CKRecordDecoder` hands back.
    ///
    /// - Throws: `EncodingError.invalidValue` when `snapshot` is a removal, which has no record to send, and whatever
    ///   the base `encode` throws.
    public func encode<Server: SyncableServer>(_ snapshot: Database<Server>.Snapshot, in zoneID: CKRecordZone.ID, schema: JSONSchema) throws -> CKRecord
    where Server.Tag == CKRecord.SystemFields {
        guard let json = snapshot.json else {
            throw EncodingError.invalidValue(snapshot.id.type, EncodingError.Context(codingPath: [], debugDescription: "A removal has no record to send."))
        }
        let recordID = try CKRecord.ID(type: snapshot.id.type, id: snapshot.id.id, zoneID: zoneID)
        guard let restored = snapshot.tag.map(CKRecord.init(systemFields:)),
              restored.recordID == recordID, restored.recordType == snapshot.id.type
        else {
            let record = try encode(json, recordType: snapshot.id.type, recordID: recordID, schema: schema)
            record[CKRecord.modifiedField] = snapshot.modified
            return record
        }
        let record = try encode(json, into: restored, schema: schema, clearing: true, only: snapshot.patch?.keys)
        record[CKRecord.modifiedField] = snapshot.modified
        return record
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
