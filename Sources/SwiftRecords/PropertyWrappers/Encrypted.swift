public import Versioning

/// A property that CloudKit stores end-to-end encrypted, in the record's `encryptedValues`, so only the user's devices
/// and the participants of a share can read it.
///
/// The wrapper leaves the JSON as it is, optionals included, and adds `"x-cloudkit": "encrypted"` to the property's schema. CloudKit cannot
/// index an encrypted field, so it never stacks with ``Indexed``. Only a top-level scalar or list of scalars can be
/// encrypted: a nested object or a dictionary would go in the plain `json` field, so its type's schema throws.
/// Whether a field is encrypted is fixed once the schema is deployed to production.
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
