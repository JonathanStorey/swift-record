public import Versioning

/// A property that CloudKit indexes, with every index CloudKit allows for its type: a `String` is queryable, sortable
/// and searchable, a list is queryable, and any other value is queryable and sortable.
///
/// The wrapper leaves the JSON as it is and adds `"x-cloudkit": [...]` to the property's schema. Write it as the only
/// or the outermost wrapper, because it chooses its indexes from the type it wraps directly.
///
/// ```swift
/// struct Note: Codable {
///     @Indexed var title: String     // "x-cloudkit": ["queryable", "searchable", "sortable"]
///     @Indexed var created: Date     // "x-cloudkit": ["queryable", "sortable"]
///     @Indexed var tags: [String]?   // "x-cloudkit": "queryable"
/// }
/// ```
@propertyWrapper
public struct Indexed<Value: Codable>: Codable, JSONAnnotatable {
    public var wrappedValue: Value

    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }

    public init(from decoder: any Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Value.self) }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }

    public static var annotations: Set<JSONAnnotation> {
        let type = (Value.self as? any OptionalType.Type)?.wrappedType ?? Value.self
        return switch type {
        case is String.Type: [.keyword("cloudkit", values: ["queryable", "sortable", "searchable"])]
        case is any Collection.Type: [.keyword("cloudkit", values: ["queryable"])]
        default: [.keyword("cloudkit", values: ["queryable", "sortable"])]
        }
    }
}

extension Indexed: Sendable where Value: Sendable {}
extension Indexed: Equatable where Value: Equatable {}
extension Indexed: Hashable where Value: Hashable {}

/// An optional property that is missing from the JSON decodes as `nil`, and a `nil` one is left out, as without the
/// wrapper.
extension KeyedDecodingContainer {
    public func decode<T: Codable>(_ type: Indexed<T?>.Type, forKey key: Key) throws -> Indexed<T?> {
        try decodeIfPresent(type, forKey: key) ?? Indexed(wrappedValue: nil)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<T: Codable>(_ value: Indexed<T?>, forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue.map { _ in value }, forKey: key)
    }
}

/// An `Optional` of any type, so a generic wrapper can look through it.
protocol OptionalType {
    static var wrappedType: Any.Type { get }
}

extension Optional: OptionalType {
    static var wrappedType: Any.Type { Wrapped.self }
}
