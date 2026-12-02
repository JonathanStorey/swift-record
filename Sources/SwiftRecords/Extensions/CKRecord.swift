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

extension CKRecord.ID {
    /// The ID of the record that holds the value of `type` whose identifier is `id`, in `zoneID`, named
    /// `<type>:<id as JSON>` with sorted keys, since record names are unique across every record type in a zone.
    convenience init(type: CKRecord.RecordType, id: some Encodable, zoneID: CKRecordZone.ID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(id), as: UTF8.self)
        self.init(recordName: "\(type):\(json)", zoneID: zoneID)
    }
}
