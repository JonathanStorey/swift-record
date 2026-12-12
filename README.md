# swift-record

CloudKit records and syncing for [swift-database](https://github.com/JonathanStorey/swift-database).

```swift
import SwiftRecords
```

## Records with real fields

`CKRecordEncoder` encodes a value as a record whose fields are its own top-level keys, typed from its schema: `Int64`,
`Double`, `String`, `Bytes` and lists of them, and a `CKAsset` for each `@Asset`, with each `@Encrypted` field in
`encryptedValues`. Anything else, such as a nested object, goes in one `json` field. `CKRecordDecoder` reads a record back
into the same JSON.

A database row with a tag restores the record CloudKit has, and sets only the top-level keys its `patch` names, so
CloudKit sends only what changed and uploads an unchanged asset only once.

## iCloud with CKSyncEngine

`CKRecordServer` syncs the signed-in user's private and shared databases through two `CKSyncEngine`s, with zones,
pushes and sharing:

```swift
import SwiftRecords

let server = CKRecordServer()
let database = try Database(for: Note.self, server: server)
try await database.start()                 // the engines sync on their own from here
try database.transaction { $0.insert(note) }   // the user's own default zone, `Default`
try database.transaction { $0.insert(note, in: "Work") }
let share = try await server.share(zone: "Work")   // for UICloudSharingController
try await server.accept(metadata)          // a share another user sent: its zone arrives with them as `owner`
server.permission(for: zone)               // .readOnly or .readWrite, from the zone's share, so the app edits only where it may
server.status.isSending                    // observable progress, pending count, errors and refusals
```

The app needs the iCloud capability with CloudKit and its container, and Push Notifications with the Remote
notifications background mode, and registers for them at launch:

```swift
UIApplication.shared.registerForRemoteNotifications()   // NSApplication.shared on macOS
```

An engine fetches only once it knows something changed: from a push, when it starts, or when the app comes to the
foreground. So `database.sync()` sends every pending change at once, but fetches only what the engines were told of,
as Apple designed `CKSyncEngine`. Without pushes, another device's changes arrive at the next launch.

Each value is a record named `<type>:<id as JSON>` in its zone, whose fields `CKRecordEncoder` writes, so a change sends
only the keys that changed. Only `@Encrypted` fields are end-to-end encrypted. A type a record cannot hold, such as a
generic one or one with a nested `@Asset`, makes `Database.init` throw. A record or zone name CloudKit refuses, such as one outside ASCII,
stops a debug build, and in a shipped app its value stays on the device, unseen by iCloud. A record over 1 MB, or a
value that cannot be made into a record, is refused and waits until the app saves it again or launches again. The database's pending values are the
list of what to send, so the engines are handed them again at each start, and at most a thousand at a time. A conflict
merges with the server's record and sends again. Signing out or switching accounts removes everything, a zone removed on
the server is removed here, and after an encrypted-data reset every value is sent again. Each zone's share is kept, so
`permission(for:)` works offline. An edit that slips into a zone shared read-only is undone, and the owner's latest is
fetched at once.

[Sync scenarios](Sources/SwiftRecords/Server/README.md) walks through what happens in each case, from accounts and
conflicts to CloudKit's errors, sharing and app versions, and grades how well each one is handled.

The app needs the iCloud capability with CloudKit, the Remote notifications background mode, and `CKSharingSupported`
in its Info.plist. CI compiles the server and tests its record mapping and a round trip through an in-memory cloud,
since the engines need a signed-in device.

## Public CloudKit collections

`PublicStorage` lets a SwiftUI view read a public collection and give each iCloud account one contribution.

```swift
@PublicStorage("post-123") private var others: [Like]   // every other account's
@PublicStorage("post-123") private var mine: Like?      // yours: set $mine to save, nil to delete
```

For sorting and limits, status, offline behavior, and CloudKit setup, see the
[PublicStorage guide](Sources/SwiftRecords/PublicStorage/README.md).

## Requirements

- [swift-database](https://github.com/JonathanStorey/swift-database), which it imports as `SwiftDatabase`
- Swift 6.3 (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS and visionOS 26

It builds only on Apple platforms, since it needs CloudKit.
