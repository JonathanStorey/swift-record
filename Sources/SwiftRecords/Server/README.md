# CKRecordServer sync scenarios

This folder holds `CKRecordServer`, which syncs a swift-database `Database` with the signed-in user's iCloud through
two `CKSyncEngine`s. This guide walks through what happens in each sync scenario, both when it succeeds and when it
fails. It covers the database's merge and rebase rules, the engines' events, CloudKit's errors, and changes between
app versions.

Each scenario is short. It says what the database, the server and the engines do, in the terms the code uses. Where
other developers have reported a pitfall with `CKSyncEngine`, the scenario says how this design meets it, and where
Point-Free's sqlite-data handles the same case differently, the scenario says how. The sources are listed at the end.

## Grades

Each scenario ends with a grade for how well this design handles it. The engines need a signed-in device, so CI tests
the record mapping and a round trip through an in-memory cloud, not the engines themselves. The grades judge the
design as the code and the sources describe it, and a test on a device may change some.

- **A** handles the scenario as it should, and needs nothing.
- **B** handles it, with a cost or a rough edge worth fixing.
- **C** can leave a value unsent, stale or out of step between devices until something else happens.
- **D** can refuse the user's data for good, hide it, or loop.

Every grade below A has a recommendation, and [Recommendations by layer](#recommendations-by-layer) gathers them,
sorted into the protocol, the database and swift-record.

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
  the private database and one for the shared database, and an app uses one server and one database per container.\
  **Grade: A.**
- **Save every state update.** Each `stateUpdate` is saved at once, as the engine's checkpoint.\
  **Grade: A.**
- **Never fetch or send from inside an event.** The server calls `fetchChanges()` and `sendChanges()` only from its
  own methods, never while it handles an engine's event, which can loop.\
  **Grade: A.**
- **Recover the type from the record ID.** The engine asks for a record by ID alone, so the type is the first part of
  the record name.\
  **Grade: A.**
- **Keep the engines' state small.** The engines hold a window of pending changes, and the database holds the rest.
  One large app transaction still slips past the window, as [A large import](#local-storage-and-processes)
  describes.\
  **Grade: B.** *Recommendation:* hand the engines at most a window's worth of each app transaction.
- **Keep the system fields.** Every record sent is restored from the last system fields CloudKit returned.\
  **Grade: A.**

## Starting up and accounts

- **First launch, signed in.** `database.start()` makes both engines with no saved state. Each engine reports
  `signIn` and fetches everything. The server hands the engines every pending row, up to the window.\
  **Grade: A.**
- **Launch with saved state.** Each engine starts from its saved token, so it fetches only what changed since. The
  engines' own list of pending changes is rebuilt from the database's pending rows. A change saved while the app was
  not running, or one the engine lost because its state was not saved before the app quit, is still sent.
  Point-Free's sqlite-data moves each change from its own table into the engine's state when the write commits, so a
  change can be lost there if the app quits before the engine saves its state.\
  **Grade: A.**
- **A crash between saving fetched rows and saving the engine's state.** An engine reports fetched records before
  the `stateUpdate` that covers them, and each is saved as it arrives. After a crash between the two, the engine
  fetches those records again from its last saved state, and they merge as equal and change nothing.\
  **Grade: A.**
- **Signed out from the start.** Values are saved and stay pending. Pending changes handed to an engine while signed
  out may be dropped by the engine. That does not matter, since the database still holds them and hands them over
  again at sign-in.\
  **Grade: A.**
- **Signing in after using the app signed out.** The engine reports `signIn`. The server keeps everything saved while
  signed out and hands it to the engines, so it uploads to the new account. This follows Apple's sample.\
  **Grade: A.**
- **Signing out.** The engine reports `signOut`. The server deletes every row and token, replaces both engines with
  new ones that start from nothing, and sets `status.account` to `.noAccount`. The device may have passed to someone
  else, so nothing of the old account's data is kept, including changes not yet sent. The app has no say. Point-Free
  lets a delegate stop the wipe and run it later, such as after asking the user.\
  **Grade: B.** *Recommendation:* add an optional closure to `CKRecordServer.init` that runs before the wipe, so the
  app can ask the user, or save what was not sent, before everything is deleted.
- **Switching accounts while the app runs.** CloudKit reports this as a sign-out, then a sign-in. The sign-out
  deletes everything, and the sign-in fetches the new account's data.\
  **Grade: B.** *Recommendation:* the same closure as for signing out.
- **Switching accounts while the app was closed.** The engines remember the account in their state, so the next
  launch reports `switchAccounts`. The server deletes everything and starts the engines over, as for a sign-out.\
  **Grade: B.** *Recommendation:* the same closure as for signing out.
- **An event from engines that were replaced.** Each set of engines has a generation number. An event from an older
  generation, still in flight after an account change, is ignored.\
  **Grade: A.**
- **iCloud restricted or temporarily unavailable.** Errors such as `notAuthenticated` and
  `accountTemporarilyUnavailable` are reported in `status.error`. The engine retries on its own, and values stay
  pending until they are sent.\
  **Grade: A.**
- **A new device, or a reinstall.** The database file is new, so there is no token. Each engine fetches every zone
  from the start. Each page of records is merged in one transaction as it arrives, and the token is saved after it,
  so an initial sync that is interrupted resumes where it stopped. Apple reports that a first fetch can be slow, at
  about 200 records a page, and that page size is the server's choice.\
  **Grade: A.**
- **A large first upload.** An app that saves many values before its first sync has many pending rows. The engines
  track 1,000 at most, so their state never grows large. Others have seen `CKSyncEngine` take minutes to restore a
  state holding hundreds of thousands of pending changes, long enough for the system to kill the app at launch.\
  **Grade: A.**
- **Starting twice.** `database.start()` starts the server once, and later calls wait for that start. A start that
  throws is tried again by the next call, which replaces the engines it had.\
  **Grade: A.**
- **Syncing now.** `database.sync()` fetches with each engine, private first, then sends with each, and throws what
  fails. Overlapping calls share work, so ten calls at once sync at most twice.\
  **Grade: A.**
- **The app leaves the foreground right after an edit.** The engine sends on a schedule of its own, a little after a
  change, so an edit made just before the user leaves the app can wait until the app runs again. Point-Free sends
  at once, in a background task, when the app is about to resign active.\
  **Grade: B.** *Recommendation:* on iOS, call `sendChanges()` on both engines inside a background task when the app
  resigns active. This stays inside `CKRecordServer`, with no new API.

## Sending local changes

- **Inserting a new value.** The row is pending against nothing, so its `revert` names every key. The database's
  observer hands it to the engine for its zone. A new record is made with every key, and the engine creates it.\
  **Grade: A.**
- **Inserting into one of the user's own zones for the first time.** The private engine is also asked to save the
  zone. If the save reaches the server before the zone does, the server answers `zoneNotFound`, the zone is saved,
  and the value is sent again.\
  **Grade: A.**
- **Editing a synced value.** The `revert` names only the top-level keys that changed. The record is restored from
  the `tag`, and only those keys are set, so CloudKit sends only them.\
  **Grade: A.**
- **Clearing an optional.** The key is gone from the JSON, so its field is set to `nil`, and the `json` field is
  rewritten too, in case the key was there.\
  **Grade: A.**
- **Emptying a list.** The encoder sends an empty list of scalars as an empty list field, and an empty list of
  references in the `json` field. Whether CloudKit keeps an empty list field is unverified. If it returns the field
  as missing, the key is missing from the fetched JSON, and a non-optional array then fails the schema, which hides
  the value on every device that fetches it.\
  **Grade: C.** *Recommendation:* test on a device, or send an empty list of scalars in the `json` field, as an empty
  list of references already is.
- **Editing a nested object.** A nested object lives in the `json` field, so only `json` is sent.\
  **Grade: A.**
- **Editing a value that holds an asset.** An asset is a file the database names for its bytes. It is uploaded only
  when its key changes, so editing a title never uploads the photo again.\
  **Grade: A.**
- **Several quick edits.** The engine holds one pending save per record, and the record is built from the row as it
  is when the engine asks for it. Five edits made before the engine sends become one record.\
  **Grade: A.**
- **Editing while an upload is in flight.** The server confirms the JSON that was sent, not what the app saved since.
  `rebase(row:)` moves the base to what was sent, so the later edit stays pending and is sent next. It is never lost,
  and never merged twice.\
  **Grade: A.**
- **Deleting a synced value.** The row keeps no JSON and stays pending as a removal, and the engine deletes the
  record. Once confirmed, the row is deleted.\
  **Grade: A.**
- **Deleting a value that never synced.** The row is deleted outright, and the engine's pending save is dropped as
  stale when it next builds a batch.\
  **Grade: A.**
- **Deleting, then inserting the same value again before it is sent.** The pending removal is replaced by a save.\
  **Grade: A.**
- **Deleting while its save is in flight.** The confirmation moves the base to the saved JSON, and the removal stays
  pending against it, so the record is deleted next. This holds even for a value whose first save was in flight,
  which the app's deletion removed outright: the confirmation leaves a pending removal for the record now on the
  server.\
  **Grade: A.**
- **Deleting a value others reference.** Each `@Reference` to it takes its action. `.nullify` clears the reference,
  or removes the id from a `@References` list, as a change to send. `.deleteSelf` deletes the value holding it, and
  so on down the chain. `.parent` acts as `.nullify` and also sets the record's `parent`.\
  **Grade: A.**
- **Inserting a value with a parent.** A `@Reference` marked `.parent` is sent as a reference field and as the
  record's `parent`, which CloudKit uses to share a record along with its parent.\
  **Grade: A.**
- **Inserting a parent and its child together.** CloudKit refuses a record whose `parent` does not exist unless the
  parent is saved in the same operation. The engines send pending changes in the order they were handed over, which
  follows the rows' ids, not the references between them, so a new `List` and its `Item` can land in separate
  batches with the item first. CloudKit then refuses the item with `referenceViolation`, and the server refuses it
  until the next launch. A type that is its own parent, such as a folder inside a folder, has the same problem
  within one type. Point-Free sorts each batch so saves go parent first, deletions go child first, and deletions go
  before saves.\
  **Grade: C.** *Recommendation:* sort each batch in `nextBatch` by the reference graph, as Point-Free does, and send
  a `referenceViolation` again, rather than refuse it, while its parent is still pending on this device.
- **A value that cannot be made into a record.** Examples are two parents, or JSON that is not an object. The value
  is refused once with `invalidArguments`. Its error is saved in its row, it appears in `status.failures`, and it is
  removed from the engine. It is tried again when the app saves it again, or at the next launch. Two parents is a
  mistake in the type, which shows only when a value is sent. Point-Free checks its schema when its engine starts.\
  **Grade: B.** *Recommendation:* refuse a type with two parents, or an `@Asset` or `@Reference` below its top
  level, in `CKRecordServer.schema(for:)`, so `Database.init` fails while the app is being written, before any value
  is sent.
- **A record over 1 MB.** CloudKit refuses a record over 1 MB with `limitExceeded`. When that record was sent alone,
  it is refused like any other value, rather than sent again forever. Keep large data in an `@Asset`, which is a
  file and does not count toward the limit. Each launch still uploads the oversized record once more, only to be
  refused again.\
  **Grade: B.** *Recommendation:* leave a `limitExceeded` refusal out of the retry at launch, since only a smaller
  value can fix it, and the app's next edit already sends it again.
- **A batch too large.** When `limitExceeded` comes back for a record sent with others, the record is handed back to
  the engine to send again.\
  **Grade: A.**
- **A type the app did not register.** Its values sync with no schema, so every key goes in the `json` field.\
  **Grade: A.**
- **A key CloudKit cannot use as a field name.** A name CloudKit refuses or keeps for itself, such as `recordName` or
  one with a hyphen, goes in the `json` field.\
  **Grade: A.**
- **Saving again after a refusal.** Any app write to the row clears its error, so the next save hands it to the
  engine again.\
  **Grade: A.**
- **Launching again after a refusal.** Each start clears every saved refusal and hands those values to the engines
  once more, since what refused them, such as a field missing from the production schema, may be fixed by now. A
  value CloudKit will never accept is therefore sent once per launch, not once per send.\
  **Grade: B.** *Recommendation:* the same as for a record over 1 MB, so a refusal that cannot heal on its own is not
  uploaded at every launch.
- **Undoing an edit before it is sent.** A value saved back to its base has no difference left, so it is no longer
  pending, and the engine drops its save as stale when it next builds a batch.\
  **Grade: A.**
- **What iCloud can read.** `CKRecordEncoder` writes every field as a plain CloudKit field. CloudKit encrypts those
  at rest, but `encryptedValues` adds end-to-end encryption, which only the user's devices can read. Point-Free
  writes every value, and its own bookkeeping, into `encryptedValues`. CloudKit fixes a field's type when the
  schema is deployed to production, and plain or encrypted is part of that type, so this cannot be changed later
  without new field names.\
  **Grade: C.** *Recommendation:* before the first production deploy, write scalar, list and `json` fields through
  `record.encryptedValues`, and read them from there. References and assets stay as they are, since CloudKit does
  not encrypt those that way. The server never queries CloudKit, so nothing is lost.

## Receiving remote changes

- **A new value from another device.** The record is decoded to JSON and merged. With nothing stored, its JSON
  becomes the value and the base, and its system fields become the `tag`.\
  **Grade: A.**
- **An edit to a value with no local changes.** The server's JSON replaces the value and becomes the base.\
  **Grade: A.**
- **An edit to a value with local changes.** The database merges three ways: the base, the local value and the
  server's. Keys only one side changed take that side. A key both sides changed is settled by its type: a
  `Mergeable` type merges by its own rule, an array of `Identifiable` elements merges by `id`, and a dictionary merges
  by key. Any conflict left takes the database's `mergeStrategy` side, `.ours` by default. The result stays pending
  against the server's value, so only what differs from it is sent.\
  **Grade: A.**
- **A value created on two devices with the same id.** There is no common base, so only what both sides share
  merges, and conflicts take the `mergeStrategy` side.\
  **Grade: A.**
- **Our own upload coming back.** A fetch may return a record this device just sent, and others have seen this happen
  even without any other device. JSON equal to the stored value ends the pending change without merging, so a counter
  that sums its changes never counts them twice.\
  **Grade: A.**
- **The same page delivered twice.** Merging the same record twice changes nothing the second time.\
  **Grade: A.**
- **A removal on another device, with no local changes.** The row is deleted, and each reference to it takes its
  action on this device.\
  **Grade: A.**
- **A removal on another device, with local edits.** The removal wins and the row is deleted. This matches CloudKit,
  which applies a deletion without checking for changes.\
  **Grade: A.**
- **A local removal against an edit from another device.** The local removal stands. The server's edit becomes the
  base, and the removal is sent against its latest tag.\
  **Grade: A.**
- **A removal that comes back after the same value was created again here.** The value created here has no base on
  the server, so the removal is ignored and the new value is sent.\
  **Grade: A.**
- **A record that holds an asset.** The asset's file is copied into the database's asset folder and named for its
  bytes. A file already there under that name is not copied again.\
  **Grade: A.**
- **A record that is not a value.** A zone's share, or any record not named `<type>:<id as JSON>`, is skipped. A
  record that cannot be decoded is skipped and logged, and is lost to this device until it changes again, as
  [A fetched record that cannot be read](#local-storage-and-processes) describes.\
  **Grade: B.** *Recommendation:* fetch an unreadable record again by ID, as that scenario recommends.
- **A record with a field this app does not declare, such as an optional property a newer version added.** Every
  field is read, whatever the schema says, so the stored JSON keeps the key, and the value still fits this app's
  schema, since an undeclared key never makes a value unreadable. When this app edits the value, it keeps the key
  and sends only what it changed. Point-Free caches such records and fills a new column from them when the app
  updates, which our stored JSON gives for free.\
  **Grade: A.**
- **A push arrives.** With the Remote notifications background mode, each engine fetches on its own when CloudKit
  sends a push.\
  **Grade: A.**

## Conflicts on send

- **CloudKit reports a conflict: another device saved first.** CloudKit answers `serverRecordChanged` with its
  record. The server merges it as a fetched record, which gives the row the server's latest `tag`, and sends the
  value again. The new record holds only the keys this device still differs on.\
  **Grade: A.**
- **Both devices edited different keys.** The merge keeps both edits, and the resend sets only this device's keys.\
  **Grade: A.**
- **Both devices edited the same key.** The key's type settles it, or else the `mergeStrategy` side.\
  **Grade: A.**
- **The record was deleted on the server since its tag.** CloudKit answers `unknownItem`. As in Apple's sample, the
  row's base moves to nothing and the value is sent again as new, so a local edit brings the record back. When the
  fetch of that deletion arrives first instead, the deletion wins, as described above.\
  **Grade: A.**
- **A removal of something already gone.** `unknownItem`, `zoneNotFound` or `userDeletedZone` on a deletion confirms
  it.\
  **Grade: A.**
- **A save confirmed, but the app quit before hearing it.** The next launch sends the value again with the old tag.
  CloudKit answers `serverRecordChanged` with the record it saved, which equals the stored value, so the merge ends
  the pending change.\
  **Grade: A.**

## Server errors

The engine retries some errors on its own, drops the change for others, and leaves it to the server to decide.
This table shows how the server answers each one.

| Error | When | What the server does | Grade |
|---|---|---|---|
| `networkFailure`, `networkUnavailable`, `serviceUnavailable`, `zoneBusy`, `requestRateLimited` | No network, or CloudKit is busy | Reports it in `status.error`. The engine retries on its own, and the value stays pending. | A |
| `notAuthenticated`, `accountTemporarilyUnavailable` | The account cannot be used right now | Reports it. The engine retries once the account is back. | A |
| `operationCancelled` | A send or fetch was cancelled | Reports it. The engine resumes from its state. | A |
| `serverRecordChanged` | Another device saved the record since its tag | Merges the server's record and sends again. | A |
| `unknownItem` on a save | The record was deleted since its tag | Sends the value again as new. | A |
| `unknownItem` on a deletion | The record is already gone | Confirms the deletion. | A |
| `zoneNotFound` with `CKErrorUserDidResetEncryptedDataKey` in the user's own zone | The user reset their encrypted data, which deleted the zone | Moves every base in the zone to nothing, saves the zone, and sends each value again as new. | A |
| `zoneNotFound` on a new record in the user's own zone | The zone was never created, was removed on another device, or cannot be created | Saves the zone, then sends the value again. | D. *Recommendation:* check zone names with a `precondition` in `ZoneID.init(name:owner:)`, so a zone CloudKit will not create never reaches CloudKit to be tried forever. See [Zones](#zones). |
| `zoneNotFound` or `userDeletedZone` otherwise | The zone was deleted, or is no longer shared with the user | Deletes the zone's values here. | A |
| `permissionFailure` in a shared zone | The user can only read the zone | Reverts the change, and reports it in `status.failures`. | B. *Recommendation:* see [Sharing](#sharing). |
| `referenceViolation` | The record's `parent` does not exist | Refuses it. | C. *Recommendation:* send parents first, and treat a missing parent that synced as removed. See [Sending local changes](#sending-local-changes) and [References across devices](#references-across-devices). |
| `quotaExceeded` | The user's iCloud is full | Reports it, and hands the value back to the engine. It stays pending until it is sent. | A |
| `limitExceeded` with other records | The batch was too large | Hands the value back to the engine for a smaller batch. | A |
| `limitExceeded` alone | The record is over 1 MB | Refuses it. | B. *Recommendation:* leave it out of the retry at launch. |
| `batchRequestFailed` | Another record in an atomic batch failed | Hands the value back to the engine. | A |
| Any other, such as `invalidArguments` or `serverRejectedRequest` | CloudKit refused the record for good | Refuses it. | A |
| A fetch that fails | Any error while fetching | Reports it in `status.error` and logs it. The engine fetches again later. | A |

*Refuses* means the error's code is saved in the row's `error` column, the value appears in `status.failures` and
the log, and it stays pending without being sent again until the app saves it again or launches again. Each launch
clears the saved errors and tries those values once more, so a refusal whose cause was fixed, such as a schema
deployed since, heals on its own, while a value CloudKit will never accept costs one attempt per launch.
`status.error` is cleared once a send succeeds. Point-Free saves none of these errors, so it keeps no record of a
refused change to try again.

## Zones

- **The default zone.** `nil` is the user's own zone named `SwiftDatabase`, created on its first save.\
  **Grade: A.**
- **Another zone of the user's.** `ZoneID(name: "Work")` is created on its first save, like the default zone.\
  **Grade: A.**
- **Removing one of the user's zones.** `server.remove(zone:)` deletes the zone's values here and asks the private
  engine to delete the zone on the server, which removes it from every device. A pending save of the zone is
  dropped first.\
  **Grade: A.**
- **Removing a zone, then saving into it before the removal is sent.** The engine is asked to delete the zone and
  then to create it again in the same send. Whether it sends both, in that order, is untested. If it sends only the
  save, the old values stay on the server, and if it sends the deletion last, the new value is lost.\
  **Grade: C.** *Recommendation:* test on a device, and if the order is not kept, hold the zone's new values until
  the deletion is confirmed, then save the zone.
- **Deleting every value in a zone from the app.** `batch.delete(zone:)` deletes each value as the app deletes one, so
  the deletions sync. The zone itself stays.\
  **Grade: A.**
- **A zone deleted on another device.** The fetch reports the zone's deletion, and its values are deleted here,
  including changes not yet sent, since the removal wins.\
  **Grade: A.**
- **The user deleted the app's data in Settings.** The fetch reports a zone deleted as `purged`. The server deletes
  every row and token and starts the engines over.\
  **Grade: A.**
- **The user reset their encrypted data while recovering their account.** The fetch reports a zone deleted as
  `encryptedDataReset`. The server lost what it held, so the zone's values are kept, their bases moved to nothing,
  and the engines start over. Every value in the zone is then sent again as new.\
  **Grade: A.**
- **The reset is heard first from a save.** CloudKit can report the reset as `zoneNotFound` on a save, with
  `CKErrorUserDidResetEncryptedDataKey` in the error's user info, before any fetch reports it. The server treats it
  as the fetch would: every base in the zone moves to nothing, the zone is saved again, and the zone's values are
  handed to the engine as new, the failed ones at once and the rest when the send ends. It never deletes them, as it
  would for a zone deleted on purpose.\
  **Grade: A.**
- **A zone save that fails for a while.** The zone is forgotten as created, so it is saved again with its next value.\
  **Grade: A.**
- **A zone CloudKit will not create.** A zone name must be ASCII and at most 255 characters, so a zone named from
  what a user typed, such as `"Café"`, cannot be created. Each of its values then meets `zoneNotFound` as a new
  record, which saves the zone again, and the engine sends again and again.\
  **Grade: D.** *Recommendation:* check the name with a `precondition` in `ZoneID.init(name:owner:)`, and make `name`
  and `owner` constants so nothing skips it. A bad name then stops the app where it is made, while the app is being
  written. Name a zone by an identifier, such as a UUID's text, and keep what the user typed in a value.
- **A zone named like the default zone.** The app names the user's default zone `nil`, which the server saves as
  the zone `SwiftDatabase`. `ZoneID(name: "SwiftDatabase")` names that same CloudKit zone, but each record fetched
  from it comes back in the default zone, so one record can become two values here, one under each name.\
  **Grade: C.** *Recommendation:* refuse that name without an owner in the same `precondition`.
- **Wiping data only here.** There is no local-only wipe for the app. Deleting the database file loses nothing on the
  server, so a fresh database fetches it all back. Others have been surprised by this. To remove data everywhere,
  delete the values or the zone.\
  **Grade: A.**

## Sharing

- **Sharing a zone.** `server.share(zone:)` returns the zone's share, creating the zone and a zone-wide `CKShare` if
  needed. Give it to `UICloudSharingController` or `ShareLink` to invite people. Only the zone's owner can share it.
  Point-Free shares a root record and its children instead, which allows sharing part of a zone, but shares a
  child only when it has one parent.\
  **Grade: A.**
- **Accepting a share.** Call `server.accept(metadata)` from the scene delegate. The shared engine fetches the zone,
  and its values arrive under a `ZoneID` whose `owner` is the sharer's record name. Their default zone arrives as
  `ZoneID(name: "SwiftDatabase", owner: ...)`.\
  **Grade: A.**
- **A participant edits.** The change goes to the shared database through the shared engine, and reaches the owner as
  any other change does.\
  **Grade: A.**
- **A read-only participant edits.** The edit is saved here and shows in the app. CloudKit then answers
  `permissionFailure`, and the change is reverted to the base this device last synced, which may be older than the
  owner's latest, and it is reported in `status.failures`. A new value inserted by a read-only participant is
  deleted. Point-Free refuses the write itself, from the share's saved permissions, before it is saved.\
  **Grade: B.** *Recommendation:* for now, fetch the server's record on `permissionFailure` and merge it, rather than
  revert to the base. Later, when sharing is revisited, let the database refuse writes to a read-only zone.
- **A participant inserts into a zone that is no longer shared.** CloudKit answers `zoneNotFound`, and the zone's
  values are deleted here.\
  **Grade: A.**
- **The owner stops sharing.** `server.stopSharing(zone:)` deletes the share. Each participant's next fetch reports
  the zone as deleted, and its values are deleted on their device.\
  **Grade: A.**
- **A participant leaves.** `server.stopSharing(zone:)` or `server.remove(zone:)` on a shared zone leaves it, which
  removes it only for them, and fetches at once so it is deleted here.\
  **Grade: A.**
- **The owner removes a participant.** The participant's next fetch reports the zone as deleted.\
  **Grade: A.**
- **The owner deletes the zone.** Every participant loses it at their next fetch.\
  **Grade: A.**
- **Share records.** A zone's share is a record in the zone. It is skipped when fetched, so it never becomes a value.\
  **Grade: A.**
- **Permissions that look stale.** Others report that a participant can keep seeing old permissions for a while after
  the owner changes them. That is CloudKit's behavior, and the server takes it as it comes.\
  **Grade: A.**

## App versions and schemas

- **A newer version adds an optional property.** An older app reads every field, so the new key is kept in its stored
  JSON. When the older app edits the value, it keeps keys it does not declare, and it sends only the keys it
  changed, so it never removes the new field. When the device later updates, the stored JSON already holds the new
  key. Apps that map records into typed models miss this, and never see a new field until the record changes again.\
  **Grade: A.**
- **A newer version stops using a property.** The key stays in the stored JSON and on the record, so older versions
  still read it.\
  **Grade: A.**
- **A newer version adds an enum case.** An older app's schema lists the cases it knows, so a value with a new case
  does not fit it. The value reads as missing in that app, and an insert over it is ignored and logged, so the older
  app never writes its own shape over the newer value. Others have lost data when an older app decoded an unknown
  case as `nil` and saved that back. The older app's user, though, sees the value vanish and their edit to it
  dropped without a word.\
  **Grade: B.** *Recommendation:* tell the app when an insert is ignored for this reason, such as with an error from
  `transaction`, so it can ask the user to update.
- **A newer version changes a property's type.** The older app cannot read the value, so it reads as missing there,
  and a value it sent is replaced by the server's. CloudKit fixes a field's type once it exists, so a new type needs
  a new property name.\
  **Grade: B.** *Recommendation:* the same as for a new enum case.
- **A newer version adds a required property.** An older value lacks the key, so it does not fit the newer schema.
  The newer app reads it as missing, and ignores an insert over it, exactly as it treats another version's value. So
  every value saved before the update, and every value an older device saves after it, is hidden in the newer app.
  Add new properties as optionals. Point-Free meets the same case with a default value for the new column.\
  **Grade: D.** *Recommendation:* add a property wrapper, such as `@Default`, that gives a property a value to use
  when its key is missing, so the schema accepts older values and the decoder fills the key.
- **A field that is not in the production schema.** CloudKit's production schema accepts only fields and record types
  deployed from development. A record with a new field is refused with `invalidArguments`, as "Cannot create or
  modify field". Deploy the schema before shipping the version that writes it. Once it is deployed, each refused value
  is sent again at the next launch, or sooner when the app saves it again.\
  **Grade: A.**
- **Renaming a type, or changing its id's type.** A value's record type is its type's name and its record name holds
  its id as JSON, so `Note` renamed `Memo`, or an `Int` id changed to a `UUID`, names different records. The renamed
  app sees none of the old ones, which stay in the database as another type's values and keep syncing, unread. Keep
  stored names and id types for good, and migrate by reading old values and inserting new ones. Point-Free offers a
  migration for one case, integer keys to UUIDs.\
  **Grade: B.** *Recommendation:* keep the rule, and later add a database helper that copies each value of an old type
  name into a new type, removing the old ones.
- **Date and Decimal strategies.** The server writes a `Date` as a `Double` and a `Decimal` as a `String`, the
  encoder's defaults, so each round-trips exactly. Changing a strategy would change the field's type, which CloudKit
  refuses once records exist.\
  **Grade: A.**
- **No clock decides a conflict.** Merges compare each side with their common base, so a device with a wrong clock
  cannot win every conflict. Point-Free keeps a modification time for each field and lets the later one win, which
  trusts each device's clock.\
  **Grade: A.**

## Keeping the database and CloudKit in step

The scenarios above follow one value through one sync. These follow how the database, the server and CloudKit stay
consistent with each other across values, zones, devices and processes.

### Names and identity

- **A value's type is its bare type name.** The database names a type with `String(describing:)`, which gives a
  nested type only its own name, so `Library.Item` and `Store.Item` are both `Item`. Their values would share one
  schema here and one record type in CloudKit, without a warning.\
  **Grade: C.** *Recommendation:* check the registered types' names when the database opens, and throw on a
  duplicate, as Point-Free checks its tables when its engine starts.
- **A generic type.** `Box<Int>` names its records `Box<Int>`. The database stores its values under that name
  without trouble, but Apple's documentation sets no rules for record type names, and a name with angle brackets is
  untested, so CloudKit may refuse every value of the type.\
  **Grade: C.** *Recommendation:* refuse the type in `CKRecordServer.schema(for:)` as the database opens, along with
  any type name that is not letters, digits and underscores, or that starts with an underscore. The database keeps
  accepting it, since only CloudKit cares.
- **Record names are ASCII, at most 255 characters, and never start with an underscore.** A record name is
  `<type>:<id as JSON>`. An `Int` or `UUID` id always fits. A `String` id with a character outside ASCII, such as
  `"café"`, or a very long one, makes a name CloudKit does not accept, so its value is refused, then tried again at
  each launch, and never syncs. So is every value of a type whose name starts with an underscore. Point-Free
  refuses such a write in the database, with an error the app can catch.\
  **Grade: D.** *Recommendation:* write each character outside ASCII in the record name as a JSON `\u` escape, which
  keeps the name valid JSON that decodes to the same id, and changes no name that works today. A name still over
  255 characters throws in `CKRecord.ID(type:id:zoneID:)`, which the encoder and the server share, and the server
  refuses that value rather than skip it, as it does now, so it shows in `status.failures`. A type whose name starts
  with an underscore is refused in `schema(for:)`.
- **The same id in two zones is two values.** A row's identity is its type, its id and its zone, as a record's is.
  Inserting a value into a second zone copies it, and the copies sync and merge apart from then on.\
  **Grade: A.**
- **Moving a value to another zone is a removal and an insert.** CloudKit cannot move a record between zones. The
  value leaves the first zone as any removal does, so references to it there take their actions, and it arrives in
  the second zone as new.\
  **Grade: A.**

### References across devices

- **References stay inside a zone.** A `@Reference` holds only an id, which the database and CloudKit both look up in
  the holder's own zone. A value can reference only values in its zone.\
  **Grade: A.**
- **A value can arrive before what it references.** The engines fetch in pages of their own choosing, and each page
  is merged as it arrives, so a note can arrive a page before its folder. Merges never check references, and reading
  the reference finds nothing until the folder arrives. Point-Free enforces foreign keys, so it holds such a record
  back until its parent arrives.\
  **Grade: A.**
- **Another device removes a value that others reference.** Each device applies the references' actions
  itself when the removal arrives. With `.nullify`, the device that removed the value also sends each cleared
  reference, and this device's own clearing equals it, so the merge ends the change without a conflict.\
  **Grade: A.**
- **Referencing a value another device just removed.** CloudKit checks only a record's `parent` for a missing target.
  A plain reference to a removed value is saved, dangling, until this device fetches the removal and takes the
  action. A `.parent` reference is refused with `referenceViolation`, and the fetched removal then clears it, which
  also clears the refusal, but the cleared value waits as [Changes a fetch causes](#changes-the-server-makes-itself)
  describes. Point-Free applies the reference's delete action as soon as CloudKit reports the parent missing.\
  **Grade: C.** *Recommendation:* when `referenceViolation` names a parent that has a tag here, so it once synced,
  delete the parent here and let its references take their actions at once.
- **CloudKit's own cascade.** A `.deleteSelf` reference is sent with CloudKit's `.deleteSelf` action, so CloudKit
  also deletes the holder when its target goes, and every device fetches that deletion. Each device's database has
  already deleted the holder by then, so the fetched deletion changes nothing. The cascade adds nothing, and it
  brings CloudKit's limits on `.deleteSelf` with it, as the next two scenarios show.\
  **Grade: B.** *Recommendation:* send every reference with CloudKit's `.none` action, since each device's database
  already deletes the holders itself and sends those deletions.
- **More than 750 `.deleteSelf` references to one value.** CloudKit lets at most 750 records reference one target
  with `.deleteSelf`, and refuses the save past that. A folder whose notes delete themselves with it can hold 750
  synced notes, and every note after that is refused.\
  **Grade: D.** *Recommendation:* send every reference with `.none`, as above.
- **A `.deleteSelf` cycle.** Others report that CloudKit refuses two records that delete themselves with each other,
  as "Cycle detected in record graph", although Apple's reference page allows circular owning references. The
  database handles a cycle itself, deleting each value once. Point-Free rejects cycles in its schema.\
  **Grade: C.** *Recommendation:* send every reference with `.none`, as above.
- **Moving a note away from a folder another device removes.** When this device moves a note that deletes itself
  with its folder to another folder, while another device removes its old folder, the order decides. If the
  removals arrive first, the note is deleted here, since CloudKit's cascade already deleted its record. If the move
  is sent first, it meets `unknownItem`, and the note is saved again as new, in its new folder. Either way every
  device ends up agreeing.\
  **Grade: A.**

### Mixed reference actions

These follow values in the cloud that reference each other with a mix of `.deleteSelf` and `.nullify`.

- **One value referenced with both actions.** A folder is referenced by notes that delete themselves with it and by
  shortcuts whose reference is only cleared. Removing the folder removes the notes and clears the shortcuts in one
  transaction, each as a change to send. On the server, CloudKit's cascade deletes the notes too, while the
  shortcuts point at nothing until the cleared shortcuts arrive. Every other device applies the same actions when it
  fetches the removal, so each ends in the same state.\
  **Grade: A.**
- **A chain that mixes actions.** A folder's notes delete themselves with it, and each note's comments only clear
  their reference to the note. Removing the folder removes the notes, and removing each note clears its comments'
  references, all in one transaction, since the database follows the chain to its end. CloudKit's cascade stops at
  the comments, whose references point at nothing on the server until the cleared comments arrive.\
  **Grade: A.**
- **One value holding both kinds.** A note deletes itself with its folder and only clears its tag. Removing the tag
  clears that key alone, as an edit to send. Removing the folder removes the note. When both go in one transaction,
  the note is removed either way, and a cleared reference on a removed note is never sent.\
  **Grade: A.**
- **Two references to the same target with different actions.** A note's `folderID` deletes itself with the folder,
  and its `previousFolderID` only clears. When that folder is removed, the note is removed, whichever reference the
  database reaches first.\
  **Grade: A.**
- **A list that deletes itself.** `@References(to: Part.self, .deleteSelf)` removes the value holding it when any one
  of its parts is removed, not when the last one is, as CloudKit does with a list of `.deleteSelf` references. A
  list whose holder should outlive its members uses `.nullify`.\
  **Grade: A.**
- **A local edit against a removal that mixes actions.** Another device removes a folder while this device has edited
  a note that deletes itself with the folder and a shortcut that only clears. The note is removed and its edit is
  lost, since a removal wins. The shortcut's reference is cleared on top of its edit, the other device's cleared
  shortcut merges with it, and the edit is sent.\
  **Grade: A.**
- **New references to a value another device removed.** While one device removes a folder, another device, offline,
  adds a note that deletes itself with the folder and a shortcut that only clears. When it sends them, CloudKit saves
  both, since it checks only a `parent` for a missing target, and its cascade does not run, since the folder is
  already gone. The device that removed the folder then fetches them. It removed the folder before they existed, and
  a merge never checks references, so it keeps a note whose folder is gone, which it never removes on its own, and
  a shortcut pointing at nothing. Only when the adding device fetches the removal does it remove the note and clear
  the shortcut, and those changes then wait, as [Changes a fetch causes](#changes-the-server-makes-itself)
  describes.\
  **Grade: C.** *Recommendation:* following the server's own changes makes the adding device send them at once.
  Closing the gap fully needs the database to remember removed ids for a while, so that a merge can take the
  action when a value arrives referencing one.

### Changes the server makes itself

- **Changes a fetch causes.** A fetched removal can change other values here through `.nullify` and `.deleteSelf`.
  They are local changes to send, written in the server's own transaction, and the server follows only the app's
  transactions. They reach the engines when a send ends or at the next launch. Usually the device that removed the
  value already sent the same changes, so nothing is lost, but a change only this device makes waits.\
  **Grade: C.** *Recommendation:* have the observer hand the engines the pending values among every transaction's
  ids, the server's included.
- **A fetched merge over a refused value.** Any write to a row clears its saved refusal, a fetched merge included. The
  merged value is pending again, and waits for the next send to end, or the next launch, like a change a fetch
  causes.\
  **Grade: C.** *Recommendation:* the same as for changes a fetch causes.
- **A refusal that arrives after a newer edit.** The server saves a refusal in the row of the value it sent. When
  the app saved that value again while it was in flight, the refusal lands on the newer value, which CloudKit never
  saw, and it waits for the next launch.\
  **Grade: C.** *Recommendation:* save a refusal only when the row's pending JSON still equals what was sent, and
  otherwise hand the value back to the engine.

### Races between devices

- **The last device to send wins a conflicting key.** With `.ours`, each device keeps its own side of a conflict.
  The device that sends second meets `serverRecordChanged`, keeps its side, and sends again, and the first device
  then fetches that value with nothing of its own left to merge. Every device ends with the last sender's key. A
  `Mergeable` type, such as a counter that sums, keeps both sides instead.\
  **Grade: A.**
- **A removal against an edit.** A removal fetched before the edit is sent wins. An edit sent before the removal is
  fetched meets `unknownItem` and brings the value back as new, as in Apple's sample. Every device ends up agreeing,
  but which way depends on timing.\
  **Grade: A.**
- **A transaction spread over several sends.** The engines choose their own batches, and the window can split a
  large transaction, so another device can fetch part of a transaction before the rest. Keep facts that must change
  together in one value.\
  **Grade: A.**
- **Removing a zone while a fetch is in flight.** `server.remove(zone:)` deletes the zone's values here at once,
  and the zone's deletion reaches CloudKit with the next send. A fetch that arrives in between brings back what
  another device changed in that zone, until the zone's deletion is sent and a fetch reports it.\
  **Grade: B.** *Recommendation:* skip fetched records in a zone whose deletion is still pending in the private
  engine.
- **Saving into a zone another device removed, in the same session.** The server knows the zone existed, so it does
  not save it again. An edit meets `zoneNotFound`, and the zone's values are deleted here, so the removal wins.\
  **Grade: A.**
- **Saving into a zone another device removed, after a relaunch.** The server forgets at each launch which zones
  exist, so it saves each zone of the user's that has pending values once. That recreates a zone another device
  removed. The edit then meets `unknownItem` and is sent as new, so the zone comes back holding only that value,
  and this device may keep the zone's other values, which no other device has any more.\
  **Grade: C.** *Recommendation:* save a zone only for a value new to the server, one without a tag, so an edit meets
  `zoneNotFound` and the removal wins, as it does within a session.
- **A new value saved into a zone another device removed.** CloudKit answers `zoneNotFound` for a new record whether
  the zone was never created or was removed, so the server creates the zone, and the new value brings it back.
  Point-Free brings back every zone this way, edits included.\
  **Grade: B.** *Recommendation:* when the zone holds values here that once synced, treat `zoneNotFound` as the
  zone's removal rather than create it again.

### Local storage and processes

- **Signing out loses unsent changes.** Signing out deletes every row, pending or not, as Apple's sample does. Changes
  not yet sent go with them.\
  **Grade: B.** *Recommendation:* the closure described under [Signing out](#starting-up-and-accounts).
- **An app extension.** A widget or share extension that writes to the same database file should not start its own
  server. Two engines on one CloudKit database compete for its changes, and two servers would overwrite each other's
  tokens. The extension's writes are pending rows, which the app hands to its engines only when a send ends or at
  its next start, since the app's observer does not see another process's writes.\
  **Grade: B.** *Recommendation:* hand the engines the pending values when the app becomes active, which picks up an
  extension's writes without a relaunch.
- **A large import.** The app's transactions are handed to the engines whole, so one transaction of a hundred
  thousand values fills the engines' state as a large first upload would without the window.\
  **Grade: C.** *Recommendation:* hand the engines at most a window's worth of each transaction, and leave the rest
  for when a send ends.
- **A missing asset file.** The database names each asset file for its bytes and never changes it, so CloudKit's
  `assetFileModified` cannot happen. A file removed from outside the database fails the save with
  `assetFileNotFound`, and the value is refused, then tried again at each launch.\
  **Grade: A.**
- **A fetched record that cannot be read.** A record whose asset cannot be copied, such as on a full disk, is skipped
  and logged. The engine's state moves past it, so this device does not see it until it changes on the server again.
  Point-Free keeps the IDs of such records and fetches them again by ID with each fetch.\
  **Grade: C.** *Recommendation:* remember each record not read, and fetch it again by ID at the next launch, as
  Point-Free does.
- **A fetched page that cannot be saved.** When SQLite cannot write a page, the error is reported in `status.error`.
  The state update that follows usually fails too, so the next launch fetches the page again from the last saved
  state. If the state update succeeds, the page is lost to this device.\
  **Grade: B.** *Recommendation:* after a page fails to save, stop saving state updates until the next launch, so
  that launch fetches the page again.

## Status and observing

- **Progress.** `status.isFetching`, `status.isSending`, `status.fetched`, `status.sent` and `status.pending` are
  observable on the main actor, for a progress view.\
  **Grade: A.**
- **Errors.** `status.error` holds what stopped the last fetch or send, and `status.failures` holds each refused value
  by id.\
  **Grade: A.**
- **Who changed what.** The server's writes reach `database.observe` with the author `"CKRecordServer"`, and the app's
  with no author. The server follows only the app's changes, since the server's own writes are usually already on
  the server. The exceptions are the changes a fetch causes, described above.\
  **Grade: C.** *Recommendation:* the same as for changes a fetch causes.
- **Confirmations.** A confirmed upload changes no value, so it is not reported to observers.\
  **Grade: A.**

## Recommendations by layer

Every grade below A, sorted by where its fix belongs, so the work can go from the ground up: the `SyncableServer`
protocol and the session it hands a server, then the database, then swift-record. Within each layer the list runs
from what most protects the user's data, and is hardest to change later, to the least. Only the first protocol item
is built so far.

### The SyncableServer protocol and its session

The database accepts any type, zone and id that it can store, and each server refuses what it cannot sync, so name
checks belong to swift-record, not to the protocol.

1. **Let a server describe each type as the database opens, and refuse a type it can never sync.** Built as
   `schema(for:)`, with an associated `Schema` that defaults to `JSONSchema`. It is how swift-record's item 11
   refuses a type before any value is sent.
2. **Let a server tell the database which zones are read-only.** The database could then refuse a write to such a
   zone before it is saved, rather than show it and revert it. This belongs with the next look at sharing.
   [A read-only participant edits](#sharing) (B).
3. **Let a server ask whether a zone holds values that once synced.** The server could then tell a zone another
   device removed from one that was never created.
   [A new value saved into a zone another device removed](#races-between-devices) (B).

### The database

1. **Fill in a missing key with a default, such as with `@Default`.** A newer version adds a required property (D),
   under [App versions and schemas](#app-versions-and-schemas).
2. **Check the registered types' names when the database opens.** Duplicate type names (C), under
   [Names and identity](#names-and-identity). A generic name is the server's to refuse.
3. **Remember removed ids for a while**, so a merge can take a reference's action when a value arrives referencing
   one. New references to a value another device removed (C), under
   [Mixed reference actions](#mixed-reference-actions).
4. **Tell the app when an insert is ignored** because the stored value is another version's. A newer version adds
   an enum case, or changes a property's type (B).
5. **A helper to rename a type.** Renaming a type, or changing its id's type (B).

### swift-record

1. **Encrypt every field** before the first production schema deploy, since it cannot change afterward.
   [What iCloud can read](#sending-local-changes) (C).
2. **Send parents before children**, and send a `referenceViolation` again while its parent is pending here.
   [Inserting a parent and its child together](#sending-local-changes) (C).
3. **Send every reference with CloudKit's `.none` action.** More than 750 `.deleteSelf` references (D), a
   `.deleteSelf` cycle (C), and CloudKit's own cascade (B), under
   [References across devices](#references-across-devices).
4. **Escape record names outside ASCII, and check zone names where they are made.** Throw past 255 characters in
   `CKRecord.ID(type:id:zoneID:)` and refuse that value rather than skip it, and check each zone name with a
   `precondition` in `ZoneID.init(name:owner:)`. Record names (D) under [Names and identity](#names-and-identity),
   and a zone CloudKit will not create (D) and a zone named like the default zone (C) under [Zones](#zones).
5. **Follow the server's own changes.** Changes a fetch causes, a fetched merge over a refused value, who changed
   what, and new references to a value another device removed (C).
6. **Save a zone only for a value new to the server.** Saving into a zone another device removed, after a relaunch
   (C), under [Races between devices](#races-between-devices).
7. **Hand the engines at most a window's worth of each transaction.** A large import (C) and keeping the engines'
   state small (B).
8. **Save a refusal only for the value that was sent.** A refusal that arrives after a newer edit (C).
9. **Fetch unreadable records again by ID**, keeping their IDs beside the engines' state. A fetched record that
   cannot be read (C) and a record that is not a value (B).
10. **Treat a missing parent that synced as removed.** Referencing a value another device just removed (C).
11. **Refuse a type CloudKit cannot hold in `schema(for:)`:** two parents, an `@Asset` or `@Reference` below the
    top level, and a generic or other unusual type name. A value that cannot be made into a record (B) and a generic
    type (C).
12. **Test empty lists, and removing a zone then saving into it, on a device.** Emptying a list (C) and removing a
    zone, then saving into it before the removal is sent (C).
13. **Send when the app leaves the foreground, and pick up pending values when it becomes active.** The app leaves
    the foreground right after an edit (B) and an app extension (B).
14. **Let the app decide before a sign-out wipe.** Signing out, switching accounts, and signing out loses unsent
    changes (B).
15. **Leave `limitExceeded` out of the retry at launch.** A record over 1 MB and launching again after a refusal (B).
16. **Smaller fixes.** Merge the server's record on `permissionFailure` (B), skip fetched records in a zone being
    removed (B), stop saving state after a page fails (B), and treat `zoneNotFound` on a new value as the zone's
    removal when the zone once synced (B), which needs the second protocol item.
17. **Test the engines on a signed-in device**, since every grade here judges the design, not a run.

## Sources

These reports informed the scenarios above:

- Apple, [CKSyncEngine documentation](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) and
  [Sync to iCloud with CKSyncEngine (WWDC23)](https://developer.apple.com/videos/play/wwdc2023/10188/)
- Apple, on names and references:
  [CKRecord.ID](https://developer.apple.com/documentation/cloudkit/ckrecord/id) for record names,
  [CKRecordZone.ID](https://developer.apple.com/documentation/cloudkit/ckrecordzone/id) for zone names,
  [CKRecord.Reference](https://developer.apple.com/documentation/cloudkit/ckrecord/reference) for the limit of 750
  `.deleteSelf` references,
  [CKModifyRecordsOperation](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation) for which
  references must have a target, and
  [referenceViolation](https://developer.apple.com/documentation/cloudkit/ckerror/referenceviolation)
- Point-Free, [sqlite-data](https://github.com/pointfreeco/sqlite-data), whose `SyncEngine` wraps `CKSyncEngine` for
  SQLite, read at commit `e72164c`: its CloudKit sources and its guides to sync and sharing
- Point-Free, [sqlite-data discussion #458](https://github.com/pointfreeco/sqlite-data/discussions/458), on large
  engine state hanging launch, and records lost to `invalidArguments`
- Christian Selig, [CKSyncEngine questions and answers](https://christianselig.com/2026/01/cksyncengine/), on
  account events, queued changes while signed out, quota and size limits, and zone deletion reasons
- Apple Developer Forums:
  [own changes fetched back](https://developer.apple.com/forums/thread/774014),
  [new fields in later versions](https://developer.apple.com/forums/thread/763641),
  [account change handling](https://developer.apple.com/forums/thread/767491),
  [initial sync on a new device](https://developer.apple.com/forums/thread/813992),
  [old data returning after a local reset](https://developer.apple.com/forums/thread/787019),
  [encrypted data reset](https://developer.apple.com/forums/thread/772544),
  [production schema fields](https://developer.apple.com/forums/thread/749729),
  [stale share permissions](https://developer.apple.com/forums/thread/849243),
  [a zone lost after accepting a share](https://developer.apple.com/forums/thread/822937),
  [whether references stay valid](https://developer.apple.com/forums/thread/766748),
  [records that reference each other](https://developer.apple.com/forums/thread/654392), and
  [cycles in a bulk save](https://developer.apple.com/forums/thread/659577)
- [CloudKit without a server: offline-first sync in production](https://dodecaidr.pro/en/articles/cloudkit-offline-sync/),
  on rate limits, signed-out testing and reinstalls
