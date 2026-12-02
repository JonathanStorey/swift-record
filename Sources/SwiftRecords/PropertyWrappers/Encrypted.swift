public import Versioning

/// A property that CloudKit stores encrypted, so only the record's owner can read it.
///
/// The wrapper leaves the JSON as it is and adds `"x-cloudkit": "encrypted"` to the property's schema. CloudKit cannot
/// index an encrypted field, so it never stacks with ``Indexed``.
///
/// ```swift
/// struct Note: Codable {
///     @Encrypted var body: String   // "x-cloudkit": "encrypted"
/// }
/// ```
@propertyWrapper
public struct Encrypted<Value: Codable>: Codable, JSONAnnotatable {
    public var wrappedValue: Value

    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }

    public init(from decoder: any Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Value.self) }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }

    public static var annotations: Set<JSONAnnotation> { [.keyword("cloudkit", values: ["encrypted"])] }
}

extension Encrypted: Sendable where Value: Sendable {}
extension Encrypted: Equatable where Value: Equatable {}
extension Encrypted: Hashable where Value: Hashable {}

/// An optional property that is missing from the JSON decodes as `nil`, and a `nil` one is left out, as without the
/// wrapper.
extension KeyedDecodingContainer {
    public func decode<T: Codable>(_ type: Encrypted<T?>.Type, forKey key: Key) throws -> Encrypted<T?> {
        try decodeIfPresent(type, forKey: key) ?? Encrypted(wrappedValue: nil)
    }
}

extension KeyedEncodingContainer {
    public mutating func encode<T: Codable>(_ value: Encrypted<T?>, forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue.map { _ in value }, forKey: key)
    }
}
