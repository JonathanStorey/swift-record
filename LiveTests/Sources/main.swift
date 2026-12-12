import AppKit
import CloudKit
import Foundation
import SwiftDatabase
import SwiftDatabaseTesting
@_spi(Testing) import SwiftRecords

/// Plays the shared sync scenarios through the user's real iCloud development container, then prints each one's result
/// and exits 0 when every one passed, 1 when one failed, and 2 when iCloud cannot be reached.
///
/// Both devices of a scenario run in this one process, which iCloud sees as one device, and an engine never fetches
/// its own device's changes. So each server starts its engines from nothing at every fetch, which reads every record
/// that exists, and deletes each synced value that did not come back. The scenarios needing a fault, such as signing
/// out, are left out, since only the in-memory tests bring them about.

/// iCloud as the scenarios meet it: each device is a `CKRecordServer` for the live container.
struct LiveCloud: SyncHarness {
    let container: CKContainer

    func makeServer() -> CKRecordServer {
        CKRecordServer(container: container, refetchesEverything: true)
    }
}

/// A contribution to a public collection, with a nested value that goes in the `json` field.
struct Probe: Codable, Equatable {
    var title: String
    var note: String?
    var tally: [String: Int]
}

/// Removes every zone of the private database but the default one, so a run never meets another's records.
func removeZones(in container: CKContainer) async {
    guard let zones = try? await container.privateCloudDatabase.allRecordZones().map(\.zoneID).filter({ $0 != CKRecordZone.default().zoneID }),
          !zones.isEmpty else { return }
    _ = try? await container.privateCloudDatabase.modifyRecordZones(saving: [], deleting: zones)
    print("Removed \(zones.count) zone(s)")
}

/// Runs every scenario, and answers the exit code.
func runScenarios() async -> Int32 {
    let container = CKContainer(identifier: "iCloud.com.jonathanstorey.example.SwiftRecordsLive")
    let account: CKAccountStatus = (try? await container.accountStatus()) ?? .couldNotDetermine
    guard account == .available else {
        print("iCloud is not available (account status \(account.rawValue)). Sign in to iCloud in System Settings.")
        return 2
    }
    print("Container \(container.containerIdentifier ?? "")")
    await removeZones(in: container)

    let scenarios: [SyncScenario] = SyncScenarios<LiveCloud>.supported
    var failures = 0
    for scenario in scenarios {
        let start: ContinuousClock.Instant = .now
        do {
            try await SyncScenarios(LiveCloud(container: container)).run(scenario)
            print("PASS  \(scenario)  (\(ContinuousClock.now - start))")
        } catch {
            failures += 1
            print("FAIL  \(error)")
        }
    }
    // One account's contribution to a public collection, in a collection of its own each run.
    let start: ContinuousClock.Instant = .now
    let (problems, notes) = await PublicStorage<Probe?>.check(
        Probe(title: "First", note: "Cleared by the edit", tally: ["a": 1]),
        then: Probe(title: "Second", note: nil, tally: ["a": 1]),
        meanwhile: Probe(title: "First", note: "Cleared by the edit", tally: ["c": 3]),
        merging: Probe(title: "Second", note: nil, tally: ["c": 3]),
        sortedBy: \Probe.title,
        key: "live-\(UUID().uuidString)", in: container)
    for note in notes { print("      \(note)") }
    if problems.isEmpty {
        print("PASS  publicStorage  (\(ContinuousClock.now - start))")
    } else {
        failures += 1
        print("FAIL  publicStorage: \(problems.joined(separator: " "))")
    }

    let skipped: [SyncScenario] = SyncScenario.allCases.filter { !scenarios.contains($0) }
    print("Not run here: \(skipped.map(\.rawValue).joined(separator: ", "))")

    await removeZones(in: container)
    print(failures == 0 ? "All \(scenarios.count + 1) checks passed." : "\(failures) of \(scenarios.count + 1) checks failed.")
    return failures == 0 ? 0 : 1
}

/// Runs the scenarios once the app has launched, as an app's engines expect.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            let code: Int32 = await runScenarios()
            exit(code)
        }
    }
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
