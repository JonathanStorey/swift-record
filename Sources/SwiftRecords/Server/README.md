# CKRecordServer sync scenarios

This folder holds `CKRecordServer`, which syncs a swift-database `Database` with the signed-in user's iCloud through
two `CKSyncEngine`s. This guide walks through what happens in each sync scenario, both when it succeeds and when it
fails. It covers the database's merge and rebase rules, the engines' events, CloudKit's errors, and changes between
app versions.

Each scenario is short. It says what the database, the server and the engines do, in the terms the code uses. Where
other developers have reported a pitfall with `CKSyncEngine`, the scenario says how this design meets it, and the
sources are listed at the end. The engines need a signed-in device, so CI tests the record mapping and a round trip
through an in-memory cloud, not the engines themselves.

## How the pieces fit

- **The database is the source of truth.** Each value is one row in the `values` table. The row holds the current JSON
  in `value`, the difference back to the last synced JSON (its *base*) in `revert`, the server's version of that base
  in `tag`, and the server's last refusal in `error`. A row with a `revert` is *pending*: it has changes to send.
- **The tag is the record's system fields.** `tag` holds the archived system fields of the record CloudKit last
  confirmed or sent, which include its change tag. Sending without them would make every save look stale.
- **The server writes through a session.** `CKRecordServer` never touches SQLite. It writes through
  `session.transaction { batch in ... }`, where each operation is named for the columns it writes:
  - `merge(row:)` saves a value the server sent. Its JSON becomes the base and its tag the `tag`, and local changes are
    merged on top.
  - `rebase(row:)` moves the base to the JSON that was sent and the `tag` to the new one, and leaves `value` alone.
    Whatever `value` holds beyond the new base stays pending. A row without JSON or tag moves the base to nothing, so
    the value is sent again as new.
  - `revert(id:)` sets `value` back to the base and drops the pending change. A value that never synced is deleted.
  - `delete(id:)`, `delete(zone:)` and `deleteAll()` delete rows. `deleteAll()` deletes the tokens too.
  - `rebase(zone:)` and `rebaseAll()` move every base to nothing, so everything is sent again as new.
  - `save(error:for:)` saves a refusal, and `save(token:for:)` saves an engine's state.
- **There are two engines, one per database.** The private engine syncs the user's own zones, and the shared engine
  syncs zones others shared with them. Each engine's state is saved as a token under `"private"` or `"shared"` after
  every `stateUpdate` event.
- **The engines track only a window of what to send.** The database's pending rows are the durable list of what to
  send. The engines track at most 1,000 of them at a time and are handed more when they get down to 500 or fewer, so
  their state stays small however large the upload.
- **Each value is one record.** The record type is the value's type name, such as `Note`. The record name is
  `<type>:<id as JSON>`, such as `Note:"42"`, so the type can be recovered from a record ID alone, which is all
  `nextRecordZoneChangeBatch` receives. The record's fields are the value's top-level keys, as `CKRecordEncoder`
  writes them, and everything else is in one `json` field.
- **Zones carry their owner.** `ZoneID { name, owner? }` names a zone. `nil` is the user's own zone named
  `SwiftDatabase`. A `ZoneID` without an owner is another of the user's own zones, and one with an owner is a zone
  that user shared with them. Every zone is a custom zone, since CloudKit's default zone cannot report changes or be
  shared.

## Engine rules this design follows

- **One engine per database.** Two engines on the same database compete for its events, so the server makes one for
  the private database and one for the shared database, and an app uses one server and one database per container.
- **Save every state update.** Each `stateUpdate` is saved at once, as the engine's checkpoint.
- **Never fetch or send from inside an event.** The server calls `fetchChanges()` and `sendChanges()` only from its
  own methods, never while it handles an engine's event, which can loop.
- **Recover the type from the record ID.** The engine asks for a record by ID alone, so the type is the first part of
  the record name.
- **Keep the engines' state small.** The engines hold a window of pending changes, and the database holds the rest.
- **Keep the system fields.** Every record sent is restored from the last system fields CloudKit returned.

## Starting up and accounts

- **First launch, signed in.** `database.start()` makes both engines with no saved state. Each engine reports
  `signIn` and fetches everything. The server hands the engines every pending row, up to the window.
- **Launch with saved state.** Each engine starts from its saved token, so it fetches only what changed since. The
  engines' own list of pending changes is rebuilt from the database's pending rows. A change saved while the app was
  not running, or one the engine lost because its state was not saved before the app quit, is still sent.
- **A crash between saving fetched rows and saving the engine's state.** An engine reports fetched records before
  the `stateUpdate` that covers them, and each is saved as it arrives. After a crash between the two, the engine
  fetches those records again from its last saved state, and they merge as equal and change nothing.
- **Signed out from the start.** Values are saved and stay pending. Pending changes handed to an engine while signed
  out may be dropped by the engine. That does not matter, since the database still holds them and hands them over
  again at sign-in.
- **Signing in after using the app signed out.** The engine reports `signIn`. The server keeps everything saved while
  signed out and hands it to the engines, so it uploads to the new account. This follows Apple's sample.
- **Signing out.** The engine reports `signOut`. The server deletes every row and token, replaces both engines with
  new ones that start from nothing, and sets `status.account` to `.noAccount`. The device may have passed to someone
  else, so nothing of the old account's data is kept.
- **Switching accounts while the app runs.** CloudKit reports this as a sign-out, then a sign-in. The sign-out
  deletes everything, and the sign-in fetches the new account's data.
- **Switching accounts while the app was closed.** The engines remember the account in their state, so the next
  launch reports `switchAccounts`. The server deletes everything and starts the engines over, as for a sign-out.
- **An event from engines that were replaced.** Each set of engines has a generation number. An event from an older
  generation, still in flight after an account change, is ignored.
- **iCloud restricted or temporarily unavailable.** Errors such as `notAuthenticated` and
  `accountTemporarilyUnavailable` are reported in `status.error`. The engine retries on its own, and values stay
  pending until they are sent.
- **A new device, or a reinstall.** The database file is new, so there is no token. Each engine fetches every zone
  from the start. Each page of records is merged in one transaction as it arrives, and the token is saved after it,
  so an initial sync that is interrupted resumes where it stopped. Apple reports that a first fetch can be slow, at
  about 200 records a page, and that page size is the server's choice.
- **A large first upload.** An app that saves many values before its first sync has many pending rows. The engines
  track 1,000 at most, so their state never grows large. Others have seen `CKSyncEngine` take minutes to restore a
  state holding hundreds of thousands of pending changes, long enough for the system to kill the app at launch.
- **Starting twice.** `database.start()` starts the server once, and later calls wait for that start. A start that
  throws is tried again by the next call, which replaces the engines it had.
- **Syncing now.** `database.sync()` fetches with each engine, private first, then sends with each, and throws what
  fails.
  Overlapping calls share work, so ten calls at once sync at most twice.

## Sending local changes

- **Inserting a new value.** The row is pending against nothing, so its `revert` names every key. The database's
  observer hands it to the engine for its zone. A new record is made with every key, and the engine creates it.
- **Inserting into one of the user's own zones for the first time.** The private engine is also asked to save the
  zone. If the save reaches the server before the zone does, the server answers `zoneNotFound`, the zone is saved,
  and the value is sent again.
- **Editing a synced value.** The `revert` names only the top-level keys that changed. The record is restored from
  the `tag`, and only those keys are set, so CloudKit sends only them.
- **Clearing an optional.** The key is gone from the JSON, so its field is set to `nil`, and the `json` field is
  rewritten too, in case the key was there.
- **Editing a nested object.** A nested object lives in the `json` field, so only `json` is sent.
- **Editing a value that holds an asset.** An asset is a file the database names for its bytes. It is uploaded only
  when its key changes, so editing a title never uploads the photo again.
- **Several quick edits.** The engine holds one pending save per record, and the record is built from the row as it
  is when the engine asks for it. Five edits made before the engine sends become one record.
- **Editing while an upload is in flight.** The server confirms the JSON that was sent, not what the app saved since.
  `rebase(row:)` moves the base to what was sent, so the later edit stays pending and is sent next. It is never lost,
  and never merged twice.
- **Deleting a synced value.** The row keeps no JSON and stays pending as a removal, and the engine deletes the
  record. Once confirmed, the row is deleted.
- **Deleting a value that never synced.** The row is deleted outright, and the engine's pending save is dropped as
  stale when it next builds a batch.
- **Deleting, then inserting the same value again before it is sent.** The pending removal is replaced by a save.
- **Deleting while its save is in flight.** The confirmation moves the base to the saved JSON, and the removal stays
  pending against it, so the record is deleted next. This holds even for a value whose first save was in flight,
  which the app's deletion removed outright: the confirmation leaves a pending removal for the record now on the
  server.
- **Deleting a value others reference.** Each `@Reference` to it takes its action. `.nullify` clears the reference,
  or removes the id from a `@References` list, as a change to send. `.deleteSelf` deletes the value holding it, and
  so on down the chain. `.parent` acts as `.nullify` and also sets the record's `parent`.
- **Inserting a value with a parent.** A `@Reference` marked `.parent` is sent as a reference field and as the
  record's `parent`, which CloudKit uses to share a record along with its parent.
- **A value that cannot be made into a record.** Examples are two parents, or JSON that is not an object. The value
  is refused once with `invalidArguments`. Its error is saved in its row, it appears in `status.failures`, and it is
  removed from the engine. It is tried again when the app saves it again.
- **A record over 1 MB.** CloudKit refuses a record over 1 MB with `limitExceeded`. When that record was sent alone,
  it is refused like any other value, rather than sent again forever. Keep large data in an `@Asset`, which is a
  file and does not count toward the limit.
- **A batch too large.** When `limitExceeded` comes back for a record sent with others, the record is handed back to
  the engine to send again.
- **A type the app did not register.** Its values sync with no schema, so every key goes in the `json` field.
- **A key CloudKit cannot use as a field name.** A name CloudKit refuses or keeps for itself, such as `recordName` or
  one with a hyphen, goes in the `json` field.
- **Saving again after a refusal.** Any app write to the row clears its error, so the next save hands it to the
  engine again.

## Receiving remote changes

- **A new value from another device.** The record is decoded to JSON and merged. With nothing stored, its JSON
  becomes the value and the base, and its system fields become the `tag`.
- **An edit to a value with no local changes.** The server's JSON replaces the value and becomes the base.
- **An edit to a value with local changes.** The database merges three ways: the base, the local value and the
  server's. Keys only one side changed take that side. A key both sides changed is settled by its type: a
  `Mergeable` type merges by its own rule, an array of `Identifiable` elements merges by `id`, and a dictionary merges
  by key. Any conflict left takes the database's `mergeStrategy` side, `.ours` by default. The result stays pending
  against the server's value, so only what differs from it is sent.
- **A value created on two devices with the same id.** There is no common base, so only what both sides share
  merges, and conflicts take the `mergeStrategy` side.
- **Our own upload coming back.** A fetch may return a record this device just sent, and others have seen this happen
  even without any other device. JSON equal to the stored value ends the pending change without merging, so a counter
  that sums its changes never counts them twice.
- **The same page delivered twice.** Merging the same record twice changes nothing the second time.
- **A removal on another device, with no local changes.** The row is deleted, and each reference to it takes its
  action on this device.
- **A removal on another device, with local edits.** The removal wins and the row is deleted. This matches CloudKit,
  which applies a deletion without checking for changes.
- **A local removal against an edit from another device.** The local removal stands. The server's edit becomes the
  base, and the removal is sent against its latest tag.
- **A removal that comes back after the same value was created again here.** The value created here has no base on
  the server, so the removal is ignored and the new value is sent.
- **A record that holds an asset.** The asset's file is copied into the database's asset folder and named for its
  bytes. A file already there under that name is not copied again.
- **A record that is not a value.** A zone's share, or any record not named `<type>:<id as JSON>`, is skipped. A
  record that cannot be decoded is skipped and logged.
- **A record with fields this app does not declare.** Every field is read, whatever the schema says, so the stored
  JSON keeps keys a newer app added. See the section on app versions below.
- **A push arrives.** With the Remote notifications background mode, each engine fetches on its own when CloudKit
  sends a push.

## Conflicts on send

- **Another device saved first.** CloudKit answers `serverRecordChanged` with its record. The server merges it as a
  fetched record, which gives the row the server's latest `tag`, and sends the value again. The new record holds only
  the keys this device still differs on.
- **Both devices edited different keys.** The merge keeps both edits, and the resend sets only this device's keys.
- **Both devices edited the same key.** The key's type settles it, or else the `mergeStrategy` side.
- **The record was deleted on the server since its tag.** CloudKit answers `unknownItem`. As in Apple's sample, the
  row's base moves to nothing and the value is sent again as new, so a local edit brings the record back. When the
  fetch of that deletion arrives first instead, the deletion wins, as described above.
- **A removal of something already gone.** `unknownItem`, `zoneNotFound` or `userDeletedZone` on a deletion confirms
  it.
- **A save confirmed, but the app quit before hearing it.** The next launch sends the value again with the old tag.
  CloudKit answers `serverRecordChanged` with the record it saved, which equals the stored value, so the merge ends
  the pending change.

## Server errors

The engine retries some errors on its own, drops the change for others, and leaves it to the server to decide.
This table shows how the server answers each one.

| Error | When | What the server does |
|---|---|---|
| `networkFailure`, `networkUnavailable`, `serviceUnavailable`, `zoneBusy`, `requestRateLimited` | No network, or CloudKit is busy | Reports it in `status.error`. The engine retries on its own, and the value stays pending. |
| `notAuthenticated`, `accountTemporarilyUnavailable` | The account cannot be used right now | Reports it. The engine retries once the account is back. |
| `operationCancelled` | A send or fetch was cancelled | Reports it. The engine resumes from its state. |
| `serverRecordChanged` | Another device saved the record since its tag | Merges the server's record and sends again. |
| `unknownItem` on a save | The record was deleted since its tag | Sends the value again as new. |
| `unknownItem` on a deletion | The record is already gone | Confirms the deletion. |
| `zoneNotFound` on a new record in the user's own zone | The zone was never created | Saves the zone, then sends the value again. |
| `zoneNotFound` or `userDeletedZone` otherwise | The zone was deleted, or is no longer shared with the user | Deletes the zone's values here. |
| `permissionFailure` in a shared zone | The user can only read the zone | Reverts the change, and reports it in `status.failures`. |
| `quotaExceeded` | The user's iCloud is full | Reports it, and hands the value back to the engine. It stays pending until it is sent. |
| `limitExceeded` with other records | The batch was too large | Hands the value back to the engine for a smaller batch. |
| `limitExceeded` alone | The record is over 1 MB | Refuses it. |
| `batchRequestFailed` | Another record in an atomic batch failed | Hands the value back to the engine. |
| Any other, such as `invalidArguments` or `serverRejectedRequest` | CloudKit refused the record for good | Refuses it. |
| A fetch that fails | Any error while fetching | Reports it in `status.error` and logs it. The engine fetches again later. |

*Refuses* means the error's code is saved in the row's `error` column, the value appears in `status.failures` and
the log, and it stays pending without being sent again until the app saves it again. The saved error survives a
relaunch, so a value CloudKit will never accept is not sent at every launch. `status.error` is cleared once a send
succeeds.

## Zones

- **The default zone.** `nil` is the user's own zone named `SwiftDatabase`, created on its first save.
- **Another zone of the user's.** `ZoneID(name: "Work")` is created on its first save, like the default zone.
- **Removing one of the user's zones.** `server.remove(zone:)` deletes the zone's values here and asks the private
  engine to delete the zone on the server, which removes it from every device. A pending save of the zone is
  dropped first.
- **Deleting every value in a zone from the app.** `batch.delete(zone:)` deletes each value as the app deletes one, so
  the deletions sync. The zone itself stays.
- **A zone deleted on another device.** The fetch reports the zone's deletion, and its values are deleted here.
- **The user deleted the app's data in Settings.** The fetch reports a zone deleted as `purged`. The server deletes
  every row and token and starts the engines over.
- **The user reset their encrypted data while recovering their account.** The fetch reports a zone deleted as
  `encryptedDataReset`. The server lost what it held, so the zone's values are kept, their bases moved to nothing,
  and the engines start over. Every value in the zone is then sent again as new.
- **A zone save that fails.** The zone is forgotten as created, so it is saved again with its next value.
- **Wiping data only here.** There is no local-only wipe for the app. Deleting the database file loses nothing on the
  server, so a fresh database fetches it all back. Others have been surprised by this. To remove data everywhere,
  delete the values or the zone.

## Sharing

- **Sharing a zone.** `server.share(zone:)` returns the zone's share, creating the zone and a zone-wide `CKShare` if
  needed. Give it to `UICloudSharingController` or `ShareLink` to invite people. Only the zone's owner can share it.
- **Accepting a share.** Call `server.accept(metadata)` from the scene delegate. The shared engine fetches the zone,
  and its values arrive under a `ZoneID` whose `owner` is the sharer's record name. Their default zone arrives as
  `ZoneID(name: "SwiftDatabase", owner: ...)`.
- **A participant edits.** The change goes to the shared database through the shared engine, and reaches the owner as
  any other change does.
- **A read-only participant edits.** CloudKit answers `permissionFailure`. The change is reverted so the participant
  sees the owner's value again, and it is reported in `status.failures`.
- **A participant inserts into a zone that is no longer shared.** CloudKit answers `zoneNotFound`, and the zone's
  values are deleted here.
- **The owner stops sharing.** `server.stopSharing(zone:)` deletes the share. Each participant's next fetch reports
  the zone as deleted, and its values are deleted on their device.
- **A participant leaves.** `server.stopSharing(zone:)` or `server.remove(zone:)` on a shared zone leaves it, which
  removes it only for them, and fetches at once so it is deleted here.
- **The owner removes a participant.** The participant's next fetch reports the zone as deleted.
- **The owner deletes the zone.** Every participant loses it at their next fetch.
- **Share records.** A zone's share is a record in the zone. It is skipped when fetched, so it never becomes a value.
- **Permissions that look stale.** Others report that a participant can keep seeing old permissions for a while after
  the owner changes them. That is CloudKit's behavior, and the server takes it as it comes.

## App versions and schemas

- **A newer version adds a property.** An older app reads every field, so the new key is kept in its stored JSON. When
  the older app edits the value, it keeps keys it does not declare, and it sends only the keys it changed, so it
  never removes the new field. When the device later updates, the stored JSON already holds the new key. Apps that
  map records into typed models miss this, and never see a new field until the record changes again.
- **A newer version stops using a property.** The key stays in the stored JSON and on the record, so older versions
  still read it.
- **A newer version adds an enum case.** An older app's schema lists the cases it knows, so a value with a new case
  does not fit it. The value reads as missing in that app, and an insert over it is ignored and logged, so the older
  app never writes its own shape over the newer value. Others have lost data when an older app decoded an unknown
  case as `nil` and saved that back.
- **A newer version changes a property's type.** The older app cannot read the value, so it reads as missing there,
  and a value it sent is replaced by the server's. CloudKit fixes a field's type once it exists, so a new type needs
  a new property name.
- **A newer version adds a required property.** An older value lacks the key, so it does not fit the newer schema.
  The newer app reads it as missing, and ignores an insert over it, exactly as it treats another version's value. Add
  new properties as optionals, so older values still fit.
- **A field that is not in the production schema.** CloudKit's production schema accepts only fields and record types
  deployed from development. A record with a new field is refused with `invalidArguments`, as "Cannot create or
  modify field". Deploy the schema before shipping the version that writes it. Once it is deployed, each refused value
  is sent again when the app next saves it.
- **Date and Decimal strategies.** The server writes a `Date` as a `Double` and a `Decimal` as a `String`, the
  encoder's defaults, so each round-trips exactly. Changing a strategy would change the field's type, which CloudKit
  refuses once records exist.
- **No clock decides a conflict.** Merges compare each side with their common base, so a device with a wrong clock
  cannot win every conflict.

## Status and observing

- **Progress.** `status.isFetching`, `status.isSending`, `status.fetched`, `status.sent` and `status.pending` are
  observable on the main actor, for a progress view.
- **Errors.** `status.error` holds what stopped the last fetch or send, and `status.failures` holds each refused value
  by id.
- **Who changed what.** The server's writes reach `database.observe` with the author `"CKRecordServer"`, and the app's
  with no author. The server follows only the app's changes, since the server's are already on the server.
- **Confirmations.** A confirmed upload changes no value, so it is not reported to observers.

## Known gaps

- **An encrypted-data reset reported on a save.** CloudKit can report the reset as `zoneNotFound` on a save, with
  `CKErrorUserDidResetEncryptedDataKey` in the error's user info, before any fetch reports it. The server then
  treats the zone as deleted and deletes its values here, where Apple's guidance is to send them again. The fix is to
  check that key and rebase the zone instead.
- **A newer version that adds a required property.** Its app can neither read nor replace values saved before it,
  as described above. The rule protects newer values from older apps, but it also catches this case, so new
  properties must be optional.
- **Refused values wait for an edit.** A value refused because the production schema was not deployed stays refused
  after the schema is fixed, until the app saves that value again. One fix is to hand refused values to the engines
  once at each launch.
- **Removing a zone and saving into it before the removal is sent.** The engine may be asked to delete and create
  the same zone in one send, which is untested.
- **Engines are untested on a device.** CI tests the record mapping and a round trip through an in-memory cloud. The
  engine paths in this guide follow Apple's sample and the reports below, and need a test on a signed-in device.

## Sources

These reports informed the scenarios above:

- Apple, [CKSyncEngine documentation](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) and
  [Sync to iCloud with CKSyncEngine (WWDC23)](https://developer.apple.com/videos/play/wwdc2023/10188/)
- Christian Selig, [CKSyncEngine questions and answers](https://christianselig.com/2026/01/cksyncengine/), on
  account events, queued changes while signed out, quota and size limits, and zone deletion reasons
- Point-Free, [sqlite-data discussion #458](https://github.com/pointfreeco/sqlite-data/discussions/458), on large
  engine state hanging launch, and records lost to `invalidArguments`
- Apple Developer Forums:
  [own changes fetched back](https://developer.apple.com/forums/thread/774014),
  [new fields in later versions](https://developer.apple.com/forums/thread/763641),
  [account change handling](https://developer.apple.com/forums/thread/767491),
  [initial sync on a new device](https://developer.apple.com/forums/thread/813992),
  [old data returning after a local reset](https://developer.apple.com/forums/thread/787019),
  [encrypted data reset](https://developer.apple.com/forums/thread/772544),
  [production schema fields](https://developer.apple.com/forums/thread/749729),
  [stale share permissions](https://developer.apple.com/forums/thread/849243), and
  [a zone lost after accepting a share](https://developer.apple.com/forums/thread/822937)
- [CloudKit without a server: offline-first sync in production](https://dodecaidr.pro/en/articles/cloudkit-offline-sync/),
  on rate limits, signed-out testing and reinstalls
