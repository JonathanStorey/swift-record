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
    /// A database reference, a `Reference` snapshot, holds each end as a `String` field named `source` or `target`, the
    /// name of the record of the value at that end, such as `Note:"1"`, with the property holding it in `sourcePath` or
    /// `targetPath`, so the CloudKit Console shows and queries them. They are not `CKRecord.Reference` fields, which
    /// CloudKit refuses to save before the record they point at, so uploads never need an order. The value records
    /// themselves hold nothing about their references.
    ///
    /// - Throws: `EncodingError.invalidValue` when `snapshot` is a removal, which has no record to send, and whatever
    ///   the base `encode` throws.
    public func encode<Server: SyncableServer>(_ snapshot: Database<Server>.Snapshot, in zoneID: CKRecordZone.ID, schema: JSONSchema) throws -> CKRecord
    where Server.Tag == CKRecord.SystemFields {
        guard let value = snapshot.json else {
            throw EncodingError.invalidValue(snapshot.id.type, EncodingError.Context(codingPath: [], debugDescription: "A removal has no record to send."))
        }
        let recordID = try CKRecord.ID(type: snapshot.id.type, id: snapshot.id.value, zoneID: zoneID)
        // A reference's ends become fields of their own, so they leave the JSON the base `encode` writes.
        var json: Data = value, ends: [(key: String, end: JSONRepresentation.Object)] = []
        if snapshot.id.type == CKRecord.referenceType, case .object(let pairs) = try JSONDecoder().decode(JSONRepresentation.self, from: json) {
            for (key, value) in pairs where CKRecord.referenceEnds.contains(key) {
                if case .object(let end) = value { ends.append((key, end)) }
            }
            let rest: JSONRepresentation = .object(pairs.filter { !CKRecord.referenceEnds.contains($0.key) })
            json = try JSONEncoder().encode(rest)
        }
        let keys: Set<String>? = snapshot.patch?.keys
        let record: CKRecord
        if let restored = snapshot.tag.map(CKRecord.init(systemFields:)), restored.recordID == recordID, restored.recordType == snapshot.id.type {
            record = try encode(json, into: restored, schema: schema, clearing: true, only: keys)
        } else {
            record = try encode(json, recordType: snapshot.id.type, recordID: recordID, schema: schema)
        }
        for (key, end) in ends where keys?.contains(key) != false {
            // `<type>:<id as JSON>`, the name of the value's own record, since an end's id is that same JSON text.
            guard case .string(let type)? = end.first(where: { $0.key == "type" })?.value,
                  case .string(let id)? = end.first(where: { $0.key == "id" })?.value
            else { continue }
            let path: JSONRepresentation? = end.first(where: { $0.key == "path" })?.value
            record[key] = "\(type):\(id)"
            if case .string(let path)? = path { record[key + "Path"] = path } else { record[key + "Path"] = nil }
        }
        record[CKRecord.modifiedField] = snapshot.modified
        return record
    }
}

extension CKRecord {
    /// The record type of a database reference, `Relationship.Reference`.
    static let referenceType: RecordType = "Reference"
    /// The keys of a database reference's ends, each written as a field holding its value's record name.
    static let referenceEnds: Set<String> = ["source", "target"]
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
