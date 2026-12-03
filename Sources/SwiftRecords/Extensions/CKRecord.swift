import CloudKit
import Foundation
import Versioning

extension CKRecord.ID {
    /// The ID of the record that holds the value of `type` whose identifier is `id`, in `zoneID`, named
    /// `<type>:<id as JSON>` with sorted keys, since record names are unique across every record type in a zone.
    convenience init(type: CKRecord.RecordType, id: some Encodable, zoneID: CKRecordZone.ID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(id), as: UTF8.self)
        self.init(recordName: "\(type):\(json)", zoneID: zoneID)
    }

    /// The identifier this ID names for a record of `type`, or `nil` when its name is not `<type>:<id as JSON>`,
    /// such as a zone's share.
    func identifier(for type: CKRecord.RecordType) -> JSONRepresentation? {
        guard recordName.hasPrefix(type + ":") else { return nil }
        return try? JSONDecoder().decode(JSONRepresentation.self, from: Data(recordName.dropFirst(type.count + 1).utf8))
    }
}
