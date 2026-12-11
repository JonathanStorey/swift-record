# Live CloudKit tests

A Mac app that syncs two simulated devices through real iCloud, using `CKRecordServer`. Each device is its own
database file with its own server, as two installs of an app would be. Every run uses a zone of its own, named
`Live-<run>`, and removes it at the end.

```sh
LiveTests/run.sh
```

It builds the app signed for team `8LB98M2F9C` and the container `iCloud.com.jonathanstorey.example.SwiftRecordsLive`,
then runs every scenario against CloudKit's development environment. It exits 0 when all pass, 1 on a failure, and
2 when iCloud cannot be reached. The Mac must be signed in to iCloud, and Xcode to the developer account.

Change `project.yml`, then regenerate `SwiftRecordsLive.xcodeproj` with XcodeGen and commit both.
