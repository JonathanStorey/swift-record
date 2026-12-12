# Live CloudKit tests

A Mac app that plays swift-database's shared `SyncScenario`s through real iCloud, using `CKRecordServer`: a smoke run
before a release. Each scenario's two devices are in-memory databases with servers of their own. It removes every zone
of the container's private database before and after the run.

One process is one device to iCloud, and an engine never fetches its own device's changes, so each server starts its
engines from nothing at every fetch (`CKRecordServer(container:refetchesEverything:)`, SPI for tests only). That reads
every record that exists, and deletes each synced value with nothing to send that did not come back, as deleted
elsewhere. The scenarios that need a fault, such as signing out, are not run here. The in-memory tests run all of them.

Then it checks `PublicStorage` against the container's public database (`PublicStorage.check(_:then:key:in:)`, SPI):
one contribution saved, read back by name and through the collection's query, edited, edited again from the first
version as a device that missed the edit would, which must merge, and deleted, in a new collection each run. It prints the creator CloudKit reports for the account's own record, and whether the query ran. The query
needs the `SD_collection` field queryable and the creation date sortable in the development schema.

```sh
LiveTests/run.sh
```

It builds the app signed for team `8LB98M2F9C` and the container `iCloud.com.jonathanstorey.example.SwiftRecordsLive`,
then runs the scenarios against CloudKit's development environment. It exits 0 when all pass, 1 on a failure, and
2 when iCloud cannot be reached. The Mac must be signed in to iCloud, and Xcode to the developer account.

Change `project.yml`, then regenerate `SwiftRecordsLive.xcodeproj` with XcodeGen and commit both.
