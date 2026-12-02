# swift-record

CloudKit records and syncing for [swift-database](https://github.com/JonathanStorey/swift-database).

```swift
import SwiftRecords
```

This package is a skeleton. The `CKRecord` and `CKSyncEngine` code moves here from swift-database's
`SwiftDatabaseCloudKit` target one piece at a time.

## Requirements

- [swift-database](https://github.com/JonathanStorey/swift-database), which it imports as `SwiftDatabase`

- Swift 6.3 (Xcode 26.4 or later)
- macOS, iOS, tvOS, watchOS and visionOS 26

The module builds everywhere, and is empty where CloudKit is unavailable, such as on Linux.
