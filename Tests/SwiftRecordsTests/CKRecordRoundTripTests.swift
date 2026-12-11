import CloudKit
import Foundation
@testable import SwiftRecords
import SwiftDatabase
import Synchronization
import Testing

extension CKRecordEncoderTests.Item: Identifiable {}

/// A value's stored text after it travels through a `CKRecord`, on the device that sent it and on another, and the
/// keys each change sends.
struct CKRecordRoundTripTests {
    typealias Item = CKRecordEncoderTests.Item

    struct Photo: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        @Asset var image: Data? = nil
    }

    let item = CKRecordEncoderTests().item
    let id = RecordCloud.Snapshot.ID(type: "Item", id: "42", zone: .default)
    let name = #"Item:"42""#

    /// A device's database, started, syncing with `store`.
    func device(_ store: RecordCloud.Store, for types: [any Codable.Type] = [Item.self]) async throws -> (database: Database<RecordCloud>, cloud: RecordCloud) {
        let cloud = RecordCloud(store: store)
        let database = try Database(for: types, server: cloud, file: nil)
        try await database.start()
        return (database, cloud)
    }

    /// A device that saved `item` and synced it.
    func synced(_ store: RecordCloud.Store) async throws -> (database: Database<RecordCloud>, cloud: RecordCloud) {
        let device = try await device(store)
        try device.database.transaction { $0.insert(item) }
        try await device.database.sync()
        return device
    }

    @Test func theSendingDeviceKeepsItsValueAndIsInSync() async throws {
        let (database, cloud) = try await device(RecordCloud.Store())
        try database.transaction { $0.insert(item) }
        let before = try #require(try cloud.stored(id))
        #expect(before.patch != nil, "Saved and not yet synced.")

        try await database.sync()
        let after = try #require(try cloud.stored(id))
        #expect(after.json == before.json, "The stored text is unchanged, byte for byte.")
        #expect(after.patch == nil, "Nothing is left to send.")
        #expect(try database.fetch(Item.self, id: "42") == item)

        try await database.sync()
        let again = try #require(try cloud.stored(id))
        #expect(again.json == after.json && again.patch == nil, "Fetching its own record back, read by the decoder, changes nothing.")
    }

    @Test func anotherDeviceStoresTheSameText() async throws {
        let store = RecordCloud.Store()
        let sender = try await synced(store)
        let receiver = try await device(store)
        try await receiver.database.sync()
        #expect(try receiver.cloud.stored(id)?.json == sender.cloud.stored(id)?.json, "Both devices store the same text, byte for byte.")
        #expect(try receiver.cloud.stored(id)?.patch == nil)
        #expect(try receiver.database.fetch(Item.self, id: "42") == item)
    }

    @Test func anEditSendsOnlyItsKeysAndStaysInSync() async throws {
        let store = RecordCloud.Store()
        let (database, cloud) = try await synced(store)
        var edited = item
        edited.title = "B"
        edited.count = 4
        try database.transaction { $0.insert(edited) }
        try await database.sync()
        #expect(cloud.sentKeys(name) == ["title", "count"], "Only the edited keys are sent.")
        #expect(try cloud.stored(id)?.patch == nil)

        let receiver = try await device(store)
        try await receiver.database.sync()
        #expect(try receiver.cloud.stored(id)?.json == cloud.stored(id)?.json, "The patched record reads back whole on another device.")
        #expect(try receiver.database.fetch(Item.self, id: "42") == edited)
    }

    @Test func clearingAKeyClearsItsField() async throws {
        let store = RecordCloud.Store()
        let (database, cloud) = try await synced(store)
        var edited = item
        edited.note = nil
        try database.transaction { $0.insert(edited) }
        try await database.sync()
        #expect(cloud.sentKeys(name) == ["note", "json"], "The cleared field, and the json field, which a key without a field may have been in.")
        #expect(store.records.withLock { $0[name]?["note"] == nil }, "The cloud's record no longer has it.")

        let receiver = try await device(store)
        try await receiver.database.sync()
        #expect(try receiver.database.fetch(Item.self, id: "42") == edited)
    }

    @Test func aNestedChangeSendsOnlyTheJSONField() async throws {
        let store = RecordCloud.Store()
        let (database, cloud) = try await synced(store)
        var edited = item
        edited.inner.a = 2
        try database.transaction { $0.insert(edited) }
        try await database.sync()
        #expect(cloud.sentKeys(name) == ["json"])

        let receiver = try await device(store)
        try await receiver.database.sync()
        #expect(try receiver.database.fetch(Item.self, id: "42") == edited)
    }

    @Test func anUnchangedAssetIsNotSentAgain() async throws {
        let store = RecordCloud.Store()
        let (database, cloud) = try await device(store, for: [Photo.self])
        let bytes = Data("hello".utf8)
        var photo = Photo(id: "1", title: "T", image: bytes)
        try database.transaction { $0.insert(photo) }
        try await database.sync()
        #expect(cloud.sentKeys(#"Photo:"1""#)?.contains("image") == true)

        photo.title = "U"
        try database.transaction { $0.insert(photo) }
        try await database.sync()
        #expect(cloud.sentKeys(#"Photo:"1""#) == ["title"], "The asset is uploaded once.")

        let receiver = try await device(store, for: [Photo.self])
        try await receiver.database.sync()
        #expect(try receiver.database.fetch(Photo.self, id: "1")?.title == "U")
        #expect(try receiver.database.fetch(Photo.self, id: "1")?.image == bytes)
    }
}

/// A reference between values, which travels as a `Reference` record whose ends are fields holding their values'
/// record names, while the values' own records hold nothing about it.
struct CKRecordReferenceRoundTripTests {
    struct Folder: Codable, Identifiable {
        var id: String
        var name: String = ""
        @References(to: Note.self) var notes: References<Note>

        // Written out, since Swift 6.3 drops the memberwise init of a type holding a reference.
        init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    struct Note: Codable, Identifiable {
        var id: String
        var title: String = ""
        @Reference(from: \Folder.notes) var folder: Reference<Folder>

        init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// A device's database, started, syncing with `store`.
    func device(_ store: RecordCloud.Store) async throws -> (database: Database<RecordCloud>, cloud: RecordCloud) {
        let cloud = RecordCloud(store: store)
        let database = try Database(for: [Folder.self, Note.self], server: cloud, file: nil)
        try await database.start()
        return (database, cloud)
    }

    @Test func eachEndNamesItsValuesRecord() async throws {
        let store = RecordCloud.Store()
        let sender = try await device(store)
        let folder = Folder(id: "f1", name: "Work"), note = Note(id: "n1", title: "Hello")
        try sender.database.transaction { $0.insert(note, into: folder, at: \.notes) }
        try await sender.database.sync()

        let records: [CKRecord] = store.records.withLock { Array($0.values) }
        let reference = try #require(records.first { $0.recordType == "Reference" })
        #expect(reference["source"] as? String == #"Folder:"f1""#)
        #expect(reference["target"] as? String == #"Note:"n1""#, "Text, not a CKRecord.Reference, which CloudKit refuses before its target exists.")
        #expect(reference["sourcePath"] as? String == "notes")
        #expect(reference["targetPath"] as? String == "folder")
        #expect(!((reference["json"] as? String) ?? "").contains("source"), "The ends are fields, not JSON.")

        let values = records.filter { $0.recordType != "Reference" }
        #expect(values.count == 2)
        for record in values {
            #expect(record.allKeys().allSatisfy { !($0 == "source" || $0 == "target" || $0 == "folder" || $0 == "notes") }, "A value's record holds nothing about its references.")
        }
    }

    @Test func anotherDeviceReadsTheSameReference() async throws {
        let store = RecordCloud.Store()
        let sender = try await device(store)
        try sender.database.transaction { $0.insert(Note(id: "n1", title: "Hello"), into: Folder(id: "f1", name: "Work"), at: \.notes) }
        try await sender.database.sync()

        let receiver = try await device(store)
        try await receiver.database.sync()
        let note = try #require(try receiver.database.fetch(Note.self, id: "n1"))
        #expect(try receiver.database.fetch(note.folder)?.id == "f1")
        let folder = try #require(try receiver.database.fetch(Folder.self, id: "f1"))
        #expect(try receiver.database.fetch(folder.notes).map(\.id) == ["n1"])

        // Both devices store the reference byte for byte, and fetching it back sends nothing.
        let sent = try #require(try sender.cloud.session.withLock { $0 }?.pending()).isEmpty
        let received = try #require(try receiver.cloud.session.withLock { $0 }?.pending()).isEmpty
        #expect(sent && received)
        try await receiver.database.sync()
        #expect(try receiver.cloud.session.withLock { $0 }?.pending().isEmpty == true)
    }
}
