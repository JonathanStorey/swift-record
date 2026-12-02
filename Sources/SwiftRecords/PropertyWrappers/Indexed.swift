public import Versioning

/// A property that CloudKit indexes, with every index CloudKit allows for its type: a `String` is queryable, sortable
/// and searchable, a list is queryable, and any other value is queryable and sortable.
///
/// The wrapper leaves the JSON as it is, optionals included, and adds `"x-cloudkit": [...]` to the property's schema. Write it as the only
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
public struct Indexed<Value: Codable>: JSONAnnotatedWrapper {
    public var wrappedValue: Value

    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }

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

/// An `Optional` of any type, so a generic wrapper can look through it.
private protocol OptionalType {
    static var wrappedType: Any.Type { get }
}

extension Optional: OptionalType {
    static var wrappedType: Any.Type { Wrapped.self }
}
