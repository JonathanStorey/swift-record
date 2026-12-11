public import CloudKit
import Foundation
import Versioning

/// Reads the coding keys of a plain Codable object from a public CloudKit record.
public struct CKDecoder: Sendable {
    public init() {}

    public func decode<T: Codable>(_ type: T.Type, from record: CKRecord) throws -> T {
        try decode(type, from: record, schema: PublicRecordSchema(type))
    }

    func decode<T: Codable>(_ type: T.Type, from record: CKRecord, schema: PublicRecordSchema) throws -> T {
        guard record.recordType == schema.recordType else {
            throw DecodingError.typeMismatch(type, .init(codingPath: [],
                debugDescription: "The CloudKit record has type \(record.recordType), expected \(type)."))
        }
        var fields: JSONRepresentation.Object = []
        for (key, schema) in schema.fields {
            guard let field = record.object(forKey: key) else { continue }
            let fieldType = schema.unwrapped
            if let data = field as? Data, case .string(_, .base64, _) = fieldType {
                fields.append((key, .string(data.base64EncodedString())))
            } else if let data = field as? Data {
                fields.append((key, try JSONDecoder().decode(JSONRepresentation.self, from: data)))
            } else if let value = CKRecordDecoder().json(field, as: fieldType) {
                fields.append((key, value))
            }
        }
        return try JSONRepresentation.object(fields).decode(type)
    }
}
