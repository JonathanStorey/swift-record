import CloudKit
import Foundation
import SwiftDatabase
import SwiftRecords

/// Syncs two simulated devices through the user's real iCloud development container, then prints each scenario's
/// result and exits 0 when every one passed, 1 when one failed, and 2 when iCloud cannot be reached.
///
/// Each device is its own database file with its own `CKRecordServer`, as two installs of the app would be. Every run
/// uses a zone of its own, which the first device removes at the end, so runs never see each other's records.

struct Note: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var body: String = ""
}

struct Photo: Codable, Identifiable, Equatable {
    var id: String
    var caption: String
    @Asset var image: Data? = nil
}

/// A device: a database of its own syncing with the container.
final class Device {
    let name: String
    let container: CKContainer
    let file: URL
    private(set) var database: Database<CKRecordServer>
    private(set) var server: CKRecordServer

    init(_ name: String, container: CKContainer, in folder: URL) throws {
        let directory: URL = folder.appending(path: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.name = name
        self.container = container
        self.file = directory.appending(path: "Database.sqlite")
        self.server = CKRecordServer(container: container)
        self.database = try Database(for: [Note.self, Photo.self], server: server, file: file)
    }

    /// Opens the database again with a new server, as the app's next launch would.
    ///
    /// A sync engine fetches only once it knows something changed: from a push, or when it starts. Both devices here
    /// are one app on one Mac, which gets no push for its own change, so a device learns of the other's by launching.
    func relaunch() throws {
        server = CKRecordServer(container: container)
        database = try Database(for: [Note.self, Photo.self], server: server, file: file)
    }
}

/// A scenario's failure, with what was expected.
struct Failed: Error, CustomStringConvertible {
    let description: String
}

/// Launches `device` again and syncs it until `condition` holds, up to `attempts` times, two seconds apart, since a
/// record another device saved can take a moment to show in a fetch.
func sync(_ device: Device, until condition: () throws -> Bool, attempts: Int = 10, _ what: String) async throws {
    for attempt in 1...attempts {
        try device.relaunch()
        try await device.database.sync()
        if try condition() { return }
        if attempt < attempts { try await Task.sleep(for: .seconds(2)) }
    }
    throw Failed(description: "\(device.name) never saw \(what)")
}

func expect(_ condition: Bool, _ what: String) throws {
    if !condition { throw Failed(description: what) }
}

let container = CKContainer(identifier: "iCloud.com.jonathanstorey.example.SwiftRecordsLive")
let account: CKAccountStatus = (try? await container.accountStatus()) ?? .couldNotDetermine
guard account == .available else {
    print("iCloud is not available (account status \(account.rawValue)). Sign in to iCloud in System Settings.")
    exit(2)
}

let run: String = String(UUID().uuidString.prefix(8))
/// Each scenario's own zone, so a failure never spills into the next.
var zone = Zone("Live-\(run)")
var zones: [Zone] = []
let folder: URL = URL.temporaryDirectory.appending(path: "SwiftRecordsLive-\(run)")
let a = try Device("A", container: container, in: folder)
let b = try Device("B", container: container, in: folder)
print("Run \(run), container \(container.containerIdentifier ?? "")")

var failures = 0
func scenario(_ name: String, _ body: () async throws -> Void) async {
    zone = Zone("Live-\(run)-\(zones.count + 1)")
    zones.append(zone)
    let start: ContinuousClock.Instant = .now
    do {
        try await body()
        print("PASS  \(name)  (\(ContinuousClock.now - start))")
    } catch {
        failures += 1
        print("FAIL  \(name) in \(zone.name): \(error)")
        for device in [a, b] {
            let status = device.server.status
            print("      \(device.name): pending \(status.pending), error \(status.error.map { "\($0)" } ?? "none"), failures \(status.failures.map { "\($0.key.type) \($0.key.id): \($0.value.code.rawValue)" })")
        }
    }
}

await scenario("A new value reaches the other device") {
    try a.database.transaction { $0.insert(Note(id: "1", title: "Hello", body: "From A"), in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) != nil }, "note 1")
    try expect(try b.database.fetch(Note.self, id: "1", in: zone) == Note(id: "1", title: "Hello", body: "From A"), "B's note 1 differs")
    let context = Database<CKRecordServer>.Context(a.database)
    try expect(try context.tag(of: Note(id: "1", title: ""), in: zone) != nil, "A has no tag for note 1")
    try expect(try !context.isPending(Note(id: "1", title: ""), in: zone), "A's note 1 is still pending")
}

await scenario("An edit comes back") {
    try a.database.transaction { $0.insert(Note(id: "1", title: "Hello"), in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) != nil }, "note 1")
    try b.database.transaction { $0.update(Note.self, id: "1", in: zone) { $0.title = "Edited on B" } }
    try await b.database.sync()
    try await sync(a, until: { try a.database.fetch(Note.self, id: "1", in: zone)?.title == "Edited on B" }, "B's edit")
}

await scenario("Edits to different properties on both devices both survive") {
    try a.database.transaction { $0.insert(Note(id: "1", title: "Hello"), in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) != nil }, "note 1")
    try a.database.transaction { $0.update(Note.self, id: "1", in: zone) { $0.title = "Title from A" } }
    try b.database.transaction { $0.update(Note.self, id: "1", in: zone) { $0.body = "Body from B" } }
    try await a.database.sync()
    try await b.database.sync()
    let both = Note(id: "1", title: "Title from A", body: "Body from B")
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) == both }, "both edits")
    try await sync(a, until: { try a.database.fetch(Note.self, id: "1", in: zone) == both }, "both edits")
}

await scenario("The later edit to one property wins, whichever device sends first") {
    try a.database.transaction { $0.insert(Note(id: "1", title: "Hello"), in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) != nil }, "note 1")
    try a.database.transaction { $0.update(Note.self, id: "1", in: zone) { $0.title = "Earlier, from A" } }
    try await Task.sleep(for: .milliseconds(50))
    try b.database.transaction { $0.update(Note.self, id: "1", in: zone) { $0.title = "Later, from B" } }
    // The later edit is sent first, so the earlier one meets it on the server.
    try await b.database.sync()
    try await a.database.sync()
    try await sync(a, until: { try a.database.fetch(Note.self, id: "1", in: zone)?.title == "Later, from B" }, "B's later title")
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone)?.title == "Later, from B" }, "its own title kept")
}

await scenario("An asset's bytes reach the other device") {
    var photo = Photo(id: "p1", caption: "Noise")
    let bytes = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
    photo.image = bytes
    try a.database.transaction { $0.insert(photo, in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Photo.self, id: "p1", in: zone) != nil }, "the photo")
    try expect(try b.database.fetch(Photo.self, id: "p1", in: zone)?.image == bytes, "B's photo bytes differ")
}

await scenario("A deletion reaches the other device") {
    try a.database.transaction { $0.insert(Note(id: "1", title: "Hello"), in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) != nil }, "note 1")
    try a.database.transaction { $0.delete(Note.self, id: "1", in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) == nil }, "the deletion")
}

await scenario("Many values sync in one go") {
    let notes: [Note] = (0..<300).map { Note(id: "bulk-\($0)", title: "Note \($0)") }
    try a.database.transaction { $0.insert(notes, in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.count(Note.self, in: zone) == 300 }, attempts: 20, "300 notes")
}

await scenario("Removing the zone removes it everywhere") {
    try a.database.transaction { $0.insert(Note(id: "1", title: "Hello"), in: zone) }
    try await a.database.sync()
    try await sync(b, until: { try b.database.fetch(Note.self, id: "1", in: zone) != nil }, "note 1")
    try await a.server.remove(zone: zone)
    try await a.database.sync()
    try await sync(b, until: { try b.database.count(Note.self, in: zone) == 0 && b.database.count(Photo.self, in: zone) == 0 }, "the zone's removal")
}

// Every zone this run made, so the container keeps none.
for zone in zones.dropLast() { try? await a.server.remove(zone: zone) }
try? await a.database.sync()
try? FileManager.default.removeItem(at: folder)
print(failures == 0 ? "All scenarios passed." : "\(failures) scenario(s) failed.")
exit(failures == 0 ? 0 : 1)
