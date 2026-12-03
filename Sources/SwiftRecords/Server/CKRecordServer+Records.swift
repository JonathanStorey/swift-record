import CloudKit
import Foundation
import SwiftDatabase
import Versioning

extension CKRecordServer {
    /// The name of the user's own zone the app names `nil`.
    static let defaultZoneName = "SwiftDatabase"

    /// The CloudKit zone the app names `zone`.
    static func zoneID(for zone: ZoneID?) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zone?.name ?? defaultZoneName, ownerName: zone?.owner ?? CKCurrentUserDefaultName)
    }

    /// The zone the app names for `zoneID`: `nil` for the default zone.
    static func zone(for zoneID: CKRecordZone.ID) -> ZoneID? {
        let owner = zoneID.isOwn ? nil : zoneID.ownerName
        if owner == nil, zoneID.zoneName == defaultZoneName { return nil }
        return ZoneID(name: zoneID.zoneName, owner: owner)
    }

    /// The ID of the record that holds the value `id` names: `<type>:<id as JSON>` in its zone, the name
    /// `CKRecordEncoder` gives it, or `nil` when the identifier is not valid JSON.
    static func recordID(for id: Row.ID) -> CKRecord.ID? {
        try? CKRecord.ID(type: id.type, id: id.id, zoneID: zoneID(for: id.zone))
    }

    /// The identifier `recordID` names, or `nil` when it is not one of ours, such as a zone's share.
    static func identifier(for recordID: CKRecord.ID) -> Row.ID? {
        let name = recordID.recordName
        guard let separator = name.firstIndex(of: ":"),
              let id = recordID.identifier(for: String(name[..<separator]))
        else { return nil }
        return Row.ID(type: String(name[..<separator]), id: id, zone: zone(for: recordID.zoneID))
    }
}

extension [String: JSONSchema] {
    /// The schema of `type`, or an object that declares nothing for a type the app did not register, whose keys
    /// then all go in the record's `json` field.
    func schema(for type: CKRecord.RecordType) -> JSONSchema {
        self[type] ?? .object([])
    }
}
