public import CloudKit
public import SwiftDatabase
public import Versioning

extension CKRecordDecoder {
    /// The row `record` brings in `zone`, with its system fields as the tag.
    ///
    /// - Throws: `DecodingError.dataCorrupted` when the record is not named `<type>:<id as JSON>`, such as a zone's
    ///   share, and whatever the base `decode` throws.
    public func decode<Server: SyncableServer>(_ type: Database<Server>.Row.Type, from record: CKRecord, in zone: Server.Zone, schema: JSONSchema) throws -> Database<Server>.Row {
        guard let id = record.recordID.identifier(for: record.recordType) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "The record \(record.recordID.recordName) is not named <type>:<id as JSON>."))
        }
        let json = try decode(record, schema: schema)
        return Database<Server>.Row(id: Database<Server>.Row.ID(type: record.recordType, id: id, zone: zone), json: json, tag: record.systemFields.data)
    }
}
