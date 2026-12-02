public import Versioning

/// A property that CloudKit stores encrypted, so only the record's owner can read it.
///
/// The wrapper leaves the JSON as it is, optionals included, and adds `"x-cloudkit": "encrypted"` to the property's schema. CloudKit cannot
/// index an encrypted field, so it never stacks with ``Indexed``.
///
/// ```swift
/// struct Note: Codable {
///     @Encrypted var body: String   // "x-cloudkit": "encrypted"
/// }
/// ```
@propertyWrapper
public struct Encrypted<Value: Codable>: JSONAnnotatedWrapper {
    public var wrappedValue: Value

    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }

    public static var annotations: Set<JSONAnnotation> { [.keyword("cloudkit", values: ["encrypted"])] }
}

extension Encrypted: Sendable where Value: Sendable {}
extension Encrypted: Equatable where Value: Equatable {}
extension Encrypted: Hashable where Value: Hashable {}
