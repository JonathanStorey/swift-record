public import CloudKit
public import Foundation
public import Versioning

/// Encodes a JSON object as a CloudKit record whose fields are the object's own top-level keys, the way `JSONEncoder`
/// encodes a value as JSON.
///
/// Each key the schema declares becomes a field of the nearest CloudKit type:
///
/// | Schema | Field |
/// |---|---|
/// | `boolean` | `Int64`, `0` or `1` |
/// | `integer`, including `Int` raw-value enums | `Int64` |
/// | `number` | `Double` |
/// | `number(format: .date)`, a `Date` | `Double`, or Date/Time with `.timestamp` |
/// | `number(format: .decimal)`, a `Decimal` | `String` of its exact text, or `Double` with `.double` |
/// | `string`, including `UUID`, `URL` and `String` raw-value enums | `String` |
/// | `string(format: .base64)`, `Data` | `Bytes` |
/// | `array` or `set` of any of the above | a list of that type |
/// | an `@Asset`, a string marked `x-asset` | `Asset`, a `CKAsset` of its file |
/// | a `@Reference`, an id marked `x-reference` | `Reference` to the target's record in the same zone |
/// | a `@References`, a list of ids marked `x-reference` | a list of `Reference`, in order |
///
/// A reference names the record `<target type>:<id as JSON>`, as every record is named, in the zone of the record
/// holding it, and takes the action `.deleteSelf` when its schema is marked `x-delete-self`, or `.none` otherwise.
/// A reference marked `x-parent`, a `@Reference(to:_:)` with `.parent`, also sets the record's `parent`, so CloudKit
/// shares the record with its parent. A record has at most one parent, and a list cannot be one, so a schema with two,
/// or a `@References` marked `x-parent`, throws.
/// Only a top-level `@Asset` or `@Reference` can be sent as a file or a reference, so a schema with one anywhere
/// deeper throws.
///
/// An `@Encrypted` property's field goes in the record's `encryptedValues`. Only a top-level scalar or list of scalars
/// can be encrypted, so a schema with an `@Encrypted` object, dictionary or deeper value throws, and so does a value
/// with no field type, since either would be sent in the plain `json` field.
///
/// Every other key goes in one `json` field, a JSON object of just those keys: a nested object or list, a key the
/// schema does not declare, a value with no field type, such as an integer beyond `Int64`, and a name CloudKit refuses
/// or keeps for itself.
///
/// A record name must be ASCII, from 1 to 255 characters, and not start with an underscore, and a zone name must be
/// ASCII and from 1 to 255 characters. A record named otherwise stops a debug build, since only a change to the app
/// can fix it, and otherwise throws, so the value stays where it is and never reaches CloudKit.
public struct CKRecordEncoder: Sendable {
    /// How a `Date`, a number whose schema format is `.date`, is written.
    public enum DateEncodingStrategy: Sendable {
        /// As `JSONEncoder` writes it by default: a `Double` of seconds since 2001-01-01, so it round-trips exactly.
        case deferredToDate
        /// As a CloudKit Date/Time field, which CloudKit can sort and query. CloudKit keeps it to the millisecond.
        case timestamp
    }

    /// How a `Decimal`, a number whose schema format is `.decimal`, is written. CloudKit has no decimal type.
    public enum DecimalEncodingStrategy: Sendable {
        /// As a `String` of its exact text, such as `0.1`, so it round-trips exactly. CloudKit compares it as text.
        case string
        /// As a `Double`, which CloudKit can sort and query, rounded to about 15 significant digits.
        case double
    }

    /// How a `Date` is written. The default, `.deferredToDate`, round-trips exactly.
    public var dateEncodingStrategy: DateEncodingStrategy = .deferredToDate
    /// How a `Decimal` is written. The default, `.string`, round-trips exactly.
    public var decimalEncodingStrategy: DecimalEncodingStrategy = .string

    public init() {}

    /// A new record of `recordType` named `recordID`, with the fields of the JSON object `json`, which CloudKit
    /// creates when it is saved.
    ///
    /// - Throws: `DecodingError` when `json` is not valid JSON, and `EncodingError.invalidValue` when it is not an
    ///   object.
    public func encode(_ json: Data, recordType: CKRecord.RecordType, recordID: CKRecord.ID, schema: JSONSchema) throws -> CKRecord {
        try encode(json, into: CKRecord(recordType: recordType, recordID: recordID), schema: schema)
    }

    /// The record CloudKit already has, restored from its `systemFields`, with the fields of the JSON object `json`,
    /// which CloudKit updates when it is saved.
    ///
    /// Every field the schema declares that `json` leaves without a value, such as a property now `nil`, is set to
    /// `nil`, and so is the `json` field when nothing goes in it, so saving the record clears what was removed. A
    /// declared key that can never be a field, such as a nested object, is left alone.
    ///
    /// - Throws: `DecodingError` when `json` is not valid JSON, and `EncodingError.invalidValue` when it is not an
    ///   object.
    public func encode(_ json: Data, systemFields: CKRecord.SystemFields, schema: JSONSchema) throws -> CKRecord {
        try encode(json, into: CKRecord(systemFields: systemFields), schema: schema, clearing: true)
    }
}

extension CKRecordEncoder {
    /// A new record named `recordID` with the fields of `value`, whose record type is `T`'s name, such as `Note`.
    ///
    /// - Throws: `DecodingError` when `T` has no schema, and `EncodingError.invalidValue` when `T` is not a named
    ///   type that encodes as an object.
    public func encode<T: Codable>(_ value: T, recordID: CKRecord.ID) throws -> CKRecord {
        let schema = try JSONSchema(for: T.self)
        return try encode(JSONEncoder().encode(value), recordType: schema.recordType(of: value), recordID: recordID, schema: schema)
    }

    /// A new record with the fields of `value` in `zoneID`, whose record type is `T`'s name and whose record name
    /// is `<type>:<id as JSON>`, the same name a database row of `value` has.
    ///
    /// - Throws: `DecodingError` when `T` has no schema, and `EncodingError.invalidValue` when `T` is not a named
    ///   type that encodes as an object.
    public func encode<T: Codable & Identifiable>(_ value: T, in zoneID: CKRecordZone.ID = CKRecordZone.default().zoneID) throws -> CKRecord where T.ID: Encodable {
        let schema = try JSONSchema(for: T.self)
        let recordType = try schema.recordType(of: value)
        let recordID = try CKRecord.ID(type: recordType, id: value.id, zoneID: zoneID)
        return try encode(JSONEncoder().encode(value), recordType: recordType, recordID: recordID, schema: schema)
    }

    /// The record CloudKit already has, restored from its `systemFields`, with the fields of `value`.
    ///
    /// - Throws: `DecodingError` when `T` has no schema, and `EncodingError.invalidValue` when the record's type is
    ///   not `T`'s name.
    public func encode<T: Codable>(_ value: T, systemFields: CKRecord.SystemFields) throws -> CKRecord {
        let schema = try JSONSchema(for: T.self)
        let record = try encode(JSONEncoder().encode(value), systemFields: systemFields, schema: schema)
        guard record.recordType == schema.title else {
            throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "The system fields are for a \(record.recordType), not a \(T.self)."))
        }
        return record
    }
}

extension CKRecordEncoder {
    /// `record` with a field for each key of `json` that has one, and the rest in its `json` field. An `@Encrypted`
    /// property's field goes in `encryptedValues`. When `clearing`, each declared key with a field type left without a
    /// value, and the `json` field when empty, is set to `nil`.
    ///
    /// With `keys`, only those top-level keys are set or cleared, and the `json` field only when one of them is not
    /// a field now, so a record restored from its system fields sends only what changed.
    func encode(_ json: Data, into record: CKRecord, schema: JSONSchema, clearing: Bool = false, only keys: Set<String>? = nil) throws -> CKRecord {
        let recordID = record.recordID
        guard CKRecord.ID.accepts(name: recordID.recordName), CKRecordZone.ID.accepts(name: recordID.zoneID.zoneName) else {
            let message = "The record \(recordID.recordName) in the zone \(recordID.zoneID.zoneName) has a name CloudKit refuses. A record name is ASCII, from 1 to 255 characters, and does not start with an underscore, and a zone name is ASCII and from 1 to 255 characters."
            assertionFailure(message)
            throw EncodingError.invalidValue(recordID.recordName, EncodingError.Context(codingPath: [], debugDescription: message))
        }
        guard case .object(let pairs) = try JSONDecoder().decode(JSONRepresentation.self, from: json) else {
            throw EncodingError.invalidValue(json, EncodingError.Context(codingPath: [], debugDescription: "The JSON is not an object."))
        }
        try schema.checkRecord()
        let properties = schema.properties ?? [:]
        let parents = properties.filter { $0.value.annotations.contains(.keyword("parent")) }
        var others: JSONRepresentation.Object = [], fields: Set<String> = []
        for (key, value) in pairs {
            if Self.isFieldName(key), let property = properties[key], let field = field(value, as: property, in: record.recordID.zoneID) {
                fields.insert(key)
                if keys?.contains(key) != false { record.values(for: property).setObject(field, forKey: key) }
            } else if properties[key]?.isEncrypted == true, value != .null {
                throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "\(schema.title ?? "The type").\(key) is @Encrypted, but its value has no CloudKit field type, so it would be sent in the plain json field."))
            } else {
                others.append((key: key, value: value))
            }
        }
        // A changed key without a field now is in the `json` field, or just left it.
        let writesJSON = keys.map { !$0.isSubset(of: fields) } ?? true
        if writesJSON, let text = Self.text(others) { record["json"] = text }
        if let key = parents.keys.first, keys?.contains(key) != false {
            record.parent = (record[key] as? CKRecord.Reference).map { CKRecord.Reference(recordID: $0.recordID, action: .none) }
        }
        if clearing {
            // Only a key with a field type can have left a field behind, so no other name reaches CloudKit's schema.
            let declared = properties.filter { Self.isFieldName($0.key) && $0.value.hasFieldType && keys?.contains($0.key) != false }
            let cleared = Array(declared.keys) + (writesJSON ? ["json"] : [])
            for key in cleared {
                let values = properties[key].map(record.values(for:)) ?? (record as any CKRecordKeyValueSetting)
                if values.object(forKey: key) == nil { values.setObject(nil, forKey: key) }
            }
        }
        return record
    }
}

private extension CKRecordEncoder {
    /// Names CloudKit keeps for a record's own properties, and the `json` field.
    static let reserved: Set<String> = [
        "creationDate", "creatorUserRecordID", "json", "lastModifiedUserRecordID", "modificationDate", "modifiedByDevice",
        "parent", "recordChangeTag", "recordID", "recordName", "recordType", "share",
    ]

    /// Whether CloudKit accepts `key` as a field name: an ASCII letter, then letters, digits and underscores, at most
    /// 255 in all, and not a name it keeps for itself.
    static func isFieldName(_ key: String) -> Bool {
        CKRecord.accepts(name: key) && !reserved.contains(key)
    }

    /// `others` as JSON text with sorted keys, or `nil` when there are none.
    static func text(_ others: JSONRepresentation.Object) -> NSString? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard !others.isEmpty, let data = try? encoder.encode(JSONRepresentation.object(others)) else { return nil }
        return String(decoding: data, as: UTF8.self) as NSString
    }

    /// The field for `value` under `schema`, or `nil` when CloudKit has no field type for it.
    func field(_ value: JSONRepresentation, as schema: JSONSchema, in zoneID: CKRecordZone.ID) -> (any CKRecordValue)? {
        if let target = schema.referenceTarget {
            let action: CKRecord.ReferenceAction = schema.annotations.contains(.keyword("delete-self")) ? .deleteSelf : .none
            func reference(_ id: JSONRepresentation) -> CKRecord.Reference? {
                guard id != .null, let recordID = try? CKRecord.ID(type: target, id: id, zoneID: zoneID) else { return nil }
                return CKRecord.Reference(recordID: recordID, action: action)
            }
            guard schema.items != nil else { return reference(value) }
            guard case .array(let ids) = value, !ids.isEmpty else { return nil }
            let references = ids.compactMap(reference)
            return references.count == ids.count ? references as NSArray : nil
        }
        switch (schema, value) {
        case (_, .string(let text)) where schema.isAsset:
            return URL(string: text).flatMap { $0.isFileURL ? CKAsset(fileURL: $0) : nil }
        case (.optional(let wrapped), _), (.annotated(let wrapped, _), _):
            return field(value, as: wrapped, in: zoneID)
        case let (.array(items), .array(elements)), let (.set(items), .array(elements)):
            let fields = elements.compactMap { scalar($0, as: items) }
            return fields.count == elements.count ? fields as NSArray : nil
        default:
            return scalar(value, as: schema)
        }
    }

    /// The field for a single `value` under `schema`, or `nil` when CloudKit has no field type for it.
    func scalar(_ value: JSONRepresentation, as schema: JSONSchema) -> (any CKRecordValue)? {
        switch (schema, value) {
        case (.boolean, .bool(let flag)):
            NSNumber(value: Int64(flag ? 1 : 0))
        case (.integer, .number(let text)):
            (Int64(text) ?? Double(text).flatMap { Int64(exactly: $0) }).map { NSNumber(value: $0) }
        case (.number(.some(.date)), .number(let text)) where dateEncodingStrategy == .timestamp:
            Double(text).map { NSDate(timeIntervalSinceReferenceDate: $0) }
        case (.number(.some(.decimal)), .number(let text)) where decimalEncodingStrategy == .string:
            text as NSString
        case (.number, .number(let text)):
            Double(text).map { NSNumber(value: $0) }
        case (.string(_, .some(.base64), _), .string(let text)):
            Data(base64Encoded: text).map { $0 as NSData }
        case (.string, .string(let text)):
            text as NSString
        default:
            nil
        }
    }
}

extension JSONSchema {
    /// The record type a `@Reference`'s schema points at, from its `x-reference` annotation, or `nil` when this is not
    /// a reference.
    var referenceTarget: CKRecord.RecordType? {
        for case .keyword(let name, let values) in annotations where name == "reference" { return values.first }
        return nil
    }

    /// Whether an `@Encrypted` marks this schema, so its field goes in a record's `encryptedValues`.
    var isEncrypted: Bool {
        for case .keyword(let name, let values) in annotations where name == "cloudkit" && values.contains("encrypted") { return true }
        return false
    }

    /// An object's schema for each property, by name, or `nil` when it is not an object.
    var properties: [String: JSONSchema]? {
        guard case .object(let properties, _) = self else { return nil }
        return Dictionary(properties.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    /// The schema of `type`, whose values `CKRecordServer` sends as records of the type's name.
    ///
    /// - Throws: `EncodingError.invalidValue` when CloudKit cannot hold the type's records: its name is not an ASCII
    ///   letter followed by ASCII letters, digits and underscores, such as a generic type's `Box<Int>`, or
    ///   `checkRecord()` refuses its schema.
    init(record type: any Codable.Type) throws {
        let name = String(describing: type)
        guard CKRecord.accepts(name: name) else {
            throw EncodingError.invalidValue(name, EncodingError.Context(codingPath: [], debugDescription: "\(name) is not a name CloudKit is known to accept as a record type: an ASCII letter, then ASCII letters, digits and underscores, at most 255 in all."))
        }
        self = try JSONSchema(for: type)
        try checkRecord()
    }

    /// Throws `EncodingError.invalidValue` when a record cannot hold values of this schema: one with an `@Asset` or
    /// `@Reference` below its top level, which cannot be sent as a file or a reference, with an `@Encrypted` value that
    /// has no field type or sits below its top level, which would be sent in the plain `json` field, or with more than
    /// one parent, or a list marked as one.
    func checkRecord() throws {
        let properties = self.properties ?? [:]
        for (key, property) in properties where property.unwrapped.holdsEncrypted || property.isEncrypted && !property.hasFieldType {
            throw EncodingError.invalidValue(self, EncodingError.Context(codingPath: [], debugDescription: "\(title ?? "The type").\(key) holds an @Encrypted value that CloudKit would send in the plain json field. Only a top-level scalar or list of scalars can be encrypted."))
        }
        for (keyword, wrapper) in [("asset", "@Asset"), ("reference", "@Reference")]
        where json.count(of: "x-" + keyword) != properties.values.count(where: { $0.annotations.contains(.keyword(keyword)) }) {
            throw EncodingError.invalidValue(self, EncodingError.Context(codingPath: [], debugDescription: "\(title ?? "The type") has a \(wrapper) below its top level. Only a top-level property can hold one."))
        }
        let parents = properties.values.filter { $0.annotations.contains(.keyword("parent")) }
        guard parents.count <= 1, parents.allSatisfy({ $0.items == nil }) else {
            throw EncodingError.invalidValue(self, EncodingError.Context(codingPath: [], debugDescription: "\(title ?? "The type") has more than one parent, or a list marked as one. A record has at most one parent reference."))
        }
    }
}

private extension JSONSchema {
    /// Whether this is an `@Asset`'s schema, a file URL sent as a `CKAsset`.
    var isAsset: Bool {
        annotations.contains(.keyword("asset"))
    }

    /// Whether CloudKit has a field type for this schema's values, as `field(_:as:in:)` writes them: a scalar, a list
    /// of scalars, an asset or a reference.
    var hasFieldType: Bool {
        if isAsset || referenceTarget != nil { return true }
        switch self {
        case .optional(let wrapped), .annotated(let wrapped, _): return wrapped.hasFieldType
        case .array(let items), .set(let items): return items.isScalar
        default: return isScalar
        }
    }

    /// Whether an `@Encrypted` marks this schema or any schema inside it.
    var holdsEncrypted: Bool {
        if isEncrypted { return true }
        switch self {
        case .optional(let schema), .annotated(let schema, _), .array(let schema), .set(let schema), .dictionary(let schema):
            return schema.holdsEncrypted
        case .object(let properties, _):
            return properties.contains { $0.value.holdsEncrypted }
        default:
            return false
        }
    }

    /// Whether this schema's values are a single CloudKit field value.
    var isScalar: Bool {
        switch self {
        case .boolean, .integer, .number, .string: true
        default: false
        }
    }

    /// The record type of `value`: the name of the type this schema was recorded from.
    func recordType(of value: some Any) throws -> CKRecord.RecordType {
        guard let title else {
            throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "\(type(of: value)) has no name to use as a record type."))
        }
        return title
    }
}

private extension CKRecord {
    /// Where the field of a property with `schema` goes: `encryptedValues` for an `@Encrypted` one, otherwise the
    /// record itself.
    func values(for schema: JSONSchema) -> any CKRecordKeyValueSetting {
        schema.isEncrypted ? encryptedValues : self
    }
}

private extension JSONRepresentation {
    /// How many times `key` appears as an object's key, at any depth.
    func count(of key: String) -> Int {
        switch self {
        case .object(let object): object.reduce(0) { $0 + ($1.key == key ? 1 : 0) + $1.value.count(of: key) }
        case .array(let elements): elements.reduce(0) { $0 + $1.count(of: key) }
        default: 0
        }
    }
}
