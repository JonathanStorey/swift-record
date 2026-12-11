import CloudKit
import Foundation
import SwiftDatabaseTesting
@testable import SwiftRecords
import Testing

/// Every shared sync scenario, played through `CKRecordServer`'s real event handling against `MockCloud`.
struct CKRecordServerScenarioTests {
    @Test func theMockSupportsEveryScenario() {
        #expect(SyncScenarios<MockCloud>.supported == SyncScenario.allCases)
    }

    @Test func aCopiedRecordCarriesItsTag() {
        let record = CKRecord(recordType: "Note", recordID: CKRecord.ID(recordName: "Note:\"1\""))
        record["title"] = "Hello"
        let copy: CKRecord = record.copied(tag: "7")
        #expect(copy.recordChangeTag == "7")
        #expect(copy["title"] as? String == "Hello")
        #expect(CKRecord(systemFields: copy.systemFields).recordChangeTag == "7", "The tag survives the system fields the database keeps.")
    }

    @Test(arguments: SyncScenarios<MockCloud>.supported)
    func plays(_ scenario: SyncScenario) async throws {
        try await SyncScenarios(MockCloud()).run(scenario)
    }

    /// The live smoke run's scenarios, with every fetch from nothing, so a deletion is found by what did not come back.
    @Test(arguments: SyncScenario.allCases.filter(\.faults.isEmpty))
    func playsFetchingEverything(_ scenario: SyncScenario) async throws {
        try await SyncScenarios(MockCloud(refetchesEverything: true)).run(scenario)
    }
}
