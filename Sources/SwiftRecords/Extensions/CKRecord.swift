import CloudKit
import Foundation

extension CKRecord {
    /// The record's system fields, such as its ID, type and change tag, archived.
    var systemFields: Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    /// The record whose system fields `systemFields` archives, with no fields of its own, or `nil` when it is not one.
    convenience init?(systemFields: Data) {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: systemFields) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        self.init(coder: coder)
    }
}
