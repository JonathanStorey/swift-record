# PublicStorage

`@PublicStorage` gives a SwiftUI view a read-only collection from the public database of the app’s default
CloudKit container. Use a stable key, such as a post ID, to identify a collection of a given model type.
Each iCloud account can edit or delete its own contribution.

## Use in a SwiftUI view

```swift
import Foundation
import SwiftRecords
import SwiftUI

private struct Like: Codable {
    let emoji: String
}

struct PostLikes: View {
    @PublicStorage("post-123") private var likes: [Like]

    var body: some View {
        List {
            Text("\(likes.count) likes")

            if let mine = $likes.value {
                Button("Remove my \(mine.emoji) reaction", role: .destructive) {
                    $likes.delete()
                }
            } else {
                Button("Like") {
                    $likes.save(Like(emoji: "👍"))
                }
            }

            switch $likes.status {
            case .synced:
                EmptyView()
            case .syncing:
                Text("Syncing…")
            case .offline:
                Text("Waiting for a connection")
            case .error(let error):
                Text(error.localizedDescription)
            }
        }
        .refreshable {
            await $likes.refresh()
        }
    }
}
```

For a key supplied at runtime, declare `@PublicStorage private var likes: [Like]` and initialize the backing
property with `_likes = PublicStorage(postID)` in the view’s initializer.

`likes` contains the visible contributions. Other people’s contributions appear oldest first by CloudKit’s
creation date. Your contribution appears last, including during a pending save. Editing yours keeps it in
that slot. Deleting yours removes it immediately and preserves the order of the other contributions.

`$likes.value` is your current contribution, if any. Use `$likes.binding` when a control needs a
`Binding<Like?>`. Setting the binding to a value queues a save, and setting it to `nil` queues a delete.

## Refresh and write status

PublicStorage refreshes on the first view update, when the collection key changes, when the scene returns to
`.active`, and when the iCloud account changes. Call `await $likes.refresh()` to reload manually and give pending
writes another opportunity to sync. Use `$likes.isRefreshing` and `$likes.refreshError` to track reads.

With a known iCloud account, saves and deletes update the visible collection immediately. The latest edit
becomes eligible to send after 500 ms without another edit. Transient failures retry automatically. Observe
`$likes.status` for the state of the write.

| Status | Meaning |
| --- | --- |
| `.synced` | No local edits are pending, including after CloudKit confirms a save or delete. |
| `.syncing` | An edit is waiting for the debounce, in flight, or scheduled for another attempt. |
| `.offline` | A pending edit is waiting for a connection. The local list already reflects it. |
| `.error(let error)` | A write needs attention. An edit that was queued remains available for retry. |

## Sign-in and offline behavior

- Public reads work without a signed-in iCloud account when the CloudKit schema grants public read access.
  A save or delete made before the first refresh has learned the account waits for that refresh. It produces
  `.error` with CloudKit’s `notAuthenticated` error only when no one is signed in, and the visible list stays as
  it was.
- After PublicStorage knows the account, an offline save or delete is applied locally and persisted to an
  account-scoped file. Pending changes survive closing the window or relaunching the app. PublicStorage verifies
  the active iCloud account before uploading them. An account switch keeps the previous account’s drafts queued
  under that original account.
- A small `SceneStorage` snapshot restores confirmed records for a returning scene. Windows showing the same
  collection share the live collection and write queue while the app is running. A fresh window opened offline
  can show previously confirmed records when a scene snapshot or live collection is available.

## CloudKit setup

1. Enable the app’s iCloud capability with CloudKit and configure its default container.
2. In development, nothing else: the first contribution saved creates the record type, named for the model’s Swift
   name such as `Like`, its fields, including `SD_collection` and `SD_modified`, and the queryable index on
   `SD_collection` that the collection’s query filters on. The query is not sorted, since PublicStorage sorts the
   collection itself, so no sortable index is needed.
3. Check the record type’s security roles: read for `_world`, create for `_icloud`, and write for `_creator`.
4. Before release, save a contribution of each type in development, check that `SD_collection` is queryable, and
   deploy the schema to production in the CloudKit Console. Production creates nothing on its own.

A new contribution can take several seconds to appear in other people’s queries. Your own appears at once, since
PublicStorage reads it by name.

Records use the same fields as every other record SwiftRecords writes, as `CKRecordEncoder` describes: each
coding key with a CloudKit field type is its own field, and everything else, such as a nested struct, goes in one
readable `json` String field. Dates are `Double` seconds, so they round-trip exactly. Keep deployed field types
stable. A type whose name CloudKit refuses, a generic type, and a type with an `@Encrypted` property, which the
public database cannot encrypt, are refused.

## How a contribution is found

Each account's contribution is the record named by a digest of the type, the collection key and the account's
user record name, and the `_creator` write role lets only the account that created it change it. A record at any
other name, or created by another account, is ignored, so no one can add entries for someone else. CloudKit reports
the signed-in account's own records as created by `CKCurrentUserDefaultName` rather than its user record name, and
PublicStorage counts those as the account's.

A save takes no fetch first. PublicStorage checks that the signed-in account is still the one that made the change,
so a draft never goes out under another account.

## Edits from two devices

Only one account writes a contribution, so the only conflict is between that account's own devices, such as a Mac
and an iPhone that both edited while offline. PublicStorage settles it the way swift-database merges a value:

- Each save carries the time of the edit in `SD_modified`, not the time it reached CloudKit.
- A save names the record its edit started from, so CloudKit refuses it when another device saved since.
- The two then merge key by key against the version both started from. A key changed on one side keeps that change.
  A key changed on both goes to the later edit, and to this device's edit when either time is missing or they are
  equal. A `Mergeable` value merges by its own rule, so a counter can sum.
- The merge is saved at once, with no wait, unless it is what CloudKit already has.
- A deletion always stands. An edit to a contribution deleted on another device saves it again, since it is newer.

User record names are visible as the creators of public records, so someone could create a record at another
account's name first, and that account could then not contribute to the collection. CloudKit offers no way to
reserve a name, and the record would be ignored by everyone else.

PublicStorage asserts on a contribution encoding failure in debug builds and reports `.error` in release
builds. If a record cannot be read or decoded, the rest of the collection still loads.

To inspect sync, filter Xcode or Console logs by subsystem `SwiftRecords` and category `PublicStorage`. Enable
debug-level messages to see successful operations and retry delays.
