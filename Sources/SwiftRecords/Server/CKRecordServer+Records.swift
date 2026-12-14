import CloudKit
import Foundation
import SwiftDatabase
import Versioning

extension CKRecordServer {
    /// The CloudKit zone of the same name as `zone`: the user's own when it has no owner.
    static func zoneID(for zone: Zone) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zone.name, ownerName: zone.owner ?? CKCurrentUserDefaultName)
    }

    /// The zone the app names for `zoneID`, which `session` makes, since only a session names another user's zone.
    static func zone<Server>(for zoneID: CKRecordZone.ID, in session: Database<Server>.Session) -> Zone {
        zoneID.isOwn ? Zone(zoneID.zoneName) : session.zone(named: zoneID.zoneName, owner: zoneID.ownerName)
    }

    /// The ID of the record that holds the value `id` names: `<type>:<id as JSON>` in its zone, the name
    /// `CKRecordEncoder` gives it, or `nil` when the identifier is not valid JSON.
    static func recordID<Server>(for id: Database<Server>.Snapshot.ID) -> CKRecord.ID? {
        try? CKRecord.ID(type: id.type, id: id.value, zoneID: zoneID(for: id.zone))
    }

    /// The identifier `recordID` names, or `nil` when it is not one of ours, such as a zone's share.
    static func identifier<Server>(for recordID: CKRecord.ID, in session: Database<Server>.Session) -> Database<Server>.Snapshot.ID? {
        let name = recordID.recordName
        guard let separator = name.firstIndex(of: ":"),
              let id = recordID.identifier(for: String(name[..<separator]))
        else { return nil }
        return Database<Server>.Snapshot.ID(type: String(name[..<separator]), id: id, zone: zone(for: recordID.zoneID, in: session))
    }
}

extension [String: JSONSchema] {
    /// The schema of `type`, or an object that declares nothing for a type the app did not register, whose keys
    /// then all go in the record's `json` field.
    func schema(for type: CKRecord.RecordType) -> JSONSchema {
        self[type] ?? .object([])
    }
}
