public import CloudKit
import Foundation
import Versioning

/// Encodes a plain Codable object as a public CloudKit record.
/// Each coding key names a field. Values that need JSON are stored as bytes in their own field.
public struct CKEncoder: Sendable {
    static let collectionField = "publicStorageCollection"

    public init() {}

    /// Returns the Swift type's unqualified name if it is a valid CloudKit record type.
    public func recordType(for type: any Codable.Type) throws -> CKRecord.RecordType {
        let name = String(describing: type)
        guard CKRecord.accepts(name: name), name != "Users" else {
            throw EncodingError.invalidValue(name, .init(codingPath: [],
                debugDescription: "\(name) cannot be used as a CloudKit record type."))
        }
        return name
    }

    /// Validates the name before passing it to CloudKit's record ID initializer.
    public func recordID(for name: String, in zoneID: CKRecordZone.ID = CKRecordZone.default().zoneID) throws -> CKRecord.ID {
        try validate(recordName: name, in: zoneID)
        return CKRecord.ID(recordName: name, zoneID: zoneID)
    }

    public func encode<T: Codable>(
        _ value: T,
        recordName: String,
        in zoneID: CKRecordZone.ID = CKRecordZone.default().zoneID
    ) throws -> CKRecord {
        try encode(value, recordID: recordID(for: recordName, in: zoneID))
    }

    public func encode<T: Codable>(_ value: T, recordID: CKRecord.ID) throws -> CKRecord {
        try validate(recordName: recordID.recordName, in: recordID.zoneID)
        let schema = try PublicRecordSchema(T.self)
        let record = CKRecord(recordType: schema.recordType, recordID: recordID)
        try encode(value, into: record, schema: schema)
        return record
    }

    func encode<T: Codable>(_ value: T, into record: CKRecord) throws {
        try encode(value, into: record, schema: PublicRecordSchema(T.self))
    }

    func encode<T: Codable>(_ value: T, into record: CKRecord, schema: PublicRecordSchema) throws {
        guard record.recordType == schema.recordType else {
            throw EncodingError.invalidValue(value, .init(codingPath: [],
                debugDescription: "The CloudKit record has type \(record.recordType), expected \(T.self)."))
        }
        guard case .object(let fields) = try JSONRepresentation(value) else {
            throw EncodingError.invalidValue(value, .init(codingPath: [],
                debugDescription: "A CloudKit record must encode as a keyed object."))
        }

        var encoder = CKRecordEncoder()
        encoder.dateEncodingStrategy = .timestamp
        var encoded: [String: any CKRecordValue] = [:]
        for (key, field) in fields {
            try PublicRecordSchema.check(fieldName: key)
            if case .null = field { continue }
            if let type = schema.fields[key], type.publicRecordField,
               let native = encoder.field(field, as: type) {
                encoded[key] = native
            } else {
                encoded[key] = Data(field.description.utf8) as NSData
            }
        }

        for key in schema.fields.keys where encoded[key] == nil {
            record[key] = nil
        }
        for (key, value) in encoded {
            record.setObject(value, forKey: key)
        }
    }

    private func validate(recordName: String, in zoneID: CKRecordZone.ID) throws {
        guard CKRecord.ID.accepts(name: recordName) else {
            throw EncodingError.invalidValue(recordName, .init(codingPath: [],
                debugDescription: "A CloudKit record name must have 1 to 255 ASCII characters and cannot start with an underscore."))
        }
        guard CKRecordZone.ID.accepts(name: zoneID.zoneName) else {
            throw EncodingError.invalidValue(zoneID.zoneName, .init(codingPath: [],
                debugDescription: "A CloudKit zone name must have 1 to 255 ASCII characters."))
        }
    }
}

struct PublicRecordSchema {
    private static let unsupportedAnnotations: Set<String> = ["asset", "cloudkit", "index", "reference"]

    let recordType: CKRecord.RecordType
    let fields: [String: JSONSchema]

    init<T: Codable>(_ type: T.Type) throws {
        recordType = try CKEncoder().recordType(for: type)
        let schema = try JSONSchema(for: type)
        try Self.check(schema)
        fields = schema.unwrapped.properties ?? [:]
        for key in fields.keys {
            try Self.check(fieldName: key)
        }
    }

    static func check(fieldName: String) throws {
        guard CKRecord.accepts(fieldName: fieldName), fieldName != CKEncoder.collectionField else {
            throw EncodingError.invalidValue(fieldName, .init(codingPath: [JSONRepresentation.Path.Segment.key(fieldName)],
                debugDescription: "The coding key \(fieldName) cannot be used as a CloudKit field name."))
        }
    }

    private static func check(_ schema: JSONSchema) throws {
        switch schema {
        case .annotated(let value, let annotations):
            for case .keyword(let name, _) in annotations where unsupportedAnnotations.contains(name) {
                throw EncodingError.invalidValue(schema, .init(codingPath: [],
                    debugDescription: "The public CloudKit codec requires plain Codable fields."))
            }
            try check(value)
        case .array(let value), .set(let value), .optional(let value):
            try check(value)
        case .dictionary(let value, let keys):
            try check(keys)
            try check(value)
        case .object(let fields, _), .cases(let fields, _):
            for field in fields { try check(field.value) }
        case .tuple(let items):
            for item in items { try check(item) }
        default:
            break
        }
    }
}

private extension JSONSchema {
    var publicRecordField: Bool {
        let schema = unwrapped
        switch schema {
        case .array(let element), .set(let element):
            return element.publicRecordScalar
        default:
            return schema.publicRecordScalar
        }
    }

    var publicRecordScalar: Bool {
        switch self {
        case .annotated(let value, _):
            value.publicRecordScalar
        case .boolean, .string:
            true
        case .number(let format):
            format != .decimal
        case .integer(let cases, let minimum, let maximum, _):
            // A UInt or UInt64 field must keep the same CloudKit type for values above Int64.max.
            cases != nil || minimum != 0 || maximum != nil
        default:
            false
        }
    }
}
