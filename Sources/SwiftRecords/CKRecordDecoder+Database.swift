public import CloudKit
public import Foundation
public import SwiftDatabase
public import Versioning

extension CKRecordDecoder {
    /// The snapshot `record` brings as `id`, with its system fields as the tag, and when it was modified: on the device
    /// that saved it, as its `modifiedField` holds, or else when CloudKit saved it. A database reference's ends come
    /// back from their `CKRecord.Reference` fields.
    ///
    /// - Throws: whatever the base `decode` throws.
    public func decode<Server: SyncableServer>(_ record: CKRecord, as id: Database<Server>.Snapshot.ID, schema: JSONSchema) throws -> Database<Server>.Snapshot
    where Server.Tag == CKRecord.SystemFields {
        let modified: Date? = record[CKRecord.modifiedField] as? Date ?? record.modificationDate
        // Set by the server, not the value, so it never reaches the value's JSON.
        let copy = record.copy() as! CKRecord
        copy[CKRecord.modifiedField] = nil
        var json: Data = try decode(copy, schema: schema)
        if record.recordType == CKRecord.referenceType, case .object(var pairs) = try JSONDecoder().decode(JSONRepresentation.self, from: json) {
            // Each end comes back from its `CKRecord.Reference` field, as the JSON object the encoder took it from. A
            // record saved before ends had fields keeps them in its `json` field instead.
            for key in CKRecord.referenceEnds {
                pairs.removeAll { $0.key == key + "Path" }
                guard let reference = record[key] as? CKRecord.Reference else { continue }
                let name: String = reference.recordID.recordName
                guard let separator = name.firstIndex(of: ":") else { continue }
                var end: JSONRepresentation.Object = [(key: "id", value: .string(String(name[name.index(after: separator)...]))),
                                                      (key: "type", value: .string(String(name[..<separator])))]
                if let path = record[key + "Path"] as? String { end.append((key: "path", value: .string(path))) }
                pairs.removeAll { $0.key == key }
                pairs.append((key: key, value: .object(end)))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            json = try encoder.encode(JSONRepresentation.object(pairs))
        }
        return Database<Server>.Snapshot(id: id, json: json, tag: record.systemFields, modified: modified)
    }
}

extension CKRecord {
    /// The field holding when the value was last modified on the device that saved it, so the later edit wins where two
    /// devices changed one property. Its `SD_` prefix keeps it apart from a property's field.
    public static let modifiedField: CKRecord.FieldKey = "SD_modified"
}
