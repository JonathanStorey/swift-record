import CloudKit
import CryptoKit
import Foundation
import os
import Versioning

/// One public collection of `Element` values in the public database, where each iCloud account has at most one record,
/// named for the account, so no other account can write it.
///
/// Records use `CKRecordEncoder`'s fields, the same as every other record SwiftRecords writes, with the collection's
/// name in `collectionField`.
@MainActor
struct PublicStorageCloud<Element: Codable> {
    struct Entry: Codable {
        let name: String
        let date: Date
        let value: Element
    }

    let identity: String
    /// The name of the files that keep the collection on this device.
    let storageKey: String
    /// The app's default container when `nil`, made only when a request needs it.
    private let container: CKContainer?

    init(identity: String, container: CKContainer? = nil) {
        self.identity = identity
        self.container = container
        self.storageKey = Self.digest([String(describing: Element.self), identity])
    }

    var cloudContainer: CKContainer { container ?? .default() }
    private var database: CKDatabase { cloudContainer.publicCloudDatabase }
    private var collection: String { Self.digest([identity]) }

    /// The schema of `Element`, which names the record type.
    ///
    /// - Throws: `EncodingError.invalidValue` when `Element` is not a named type, is named `Users`, which CloudKit keeps
    ///   for itself, or holds what the public database cannot, such as an `@Encrypted` property.
    func schema() throws -> JSONSchema {
        let schema: JSONSchema = try JSONSchema(for: Element.self)
        let recordType: CKRecord.RecordType = try schema.recordType(of: Element.self)
        guard CKRecord.accepts(name: recordType), recordType != "Users" else {
            throw EncodingError.invalidValue(recordType, .init(codingPath: [], debugDescription: "\(recordType) cannot be used as a CloudKit record type."))
        }
        try schema.checkPublicRecord()
        return schema
    }

    /// The record name of `account`'s contribution, which only that account can create or change.
    func name(for account: String) -> String {
        Self.digest([String(describing: Element.self), identity, account])
    }

    /// Every readable contribution, with `account`'s own read directly by its name, since a query may not list a record
    /// saved moments ago. A record that fails to arrive or to decode is left out, and the rest still load.
    func load(account: String?) async throws -> [Entry] {
        let schema: JSONSchema = try schema()
        let query = CKQuery(recordType: try schema.recordType(of: Element.self),
                            predicate: NSPredicate(format: "%K == %@", CKRecord.collectionField, collection))
        query.sortDescriptors = [NSSortDescriptor(key: CKRecord.SystemFieldKey.creationDate, ascending: true)]
        var page = try await database.records(matching: query)
        var entries: [String: Entry] = [:]
        while true {
            for (id, result) in page.matchResults {
                switch result {
                case .success(let record):
                    if let entry = entry(from: record, account: account, schema: schema) { entries[entry.name] = entry }
                case .failure(let error):
                    publicStorageLogger.error("Reading \(id.recordName, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
            }
            guard let cursor = page.queryCursor else { break }
            try Task.checkCancellation()
            page = try await database.records(continuingMatchFrom: cursor)
        }
        if let account { entries[name(for: account)] = try await own(account: account, schema: schema) }
        return Array(entries.values)
    }

    /// `account`'s contribution, read directly by its name, or `nil` when it has none.
    func own(account: String, schema: JSONSchema) async throws -> Entry? {
        do {
            let record: CKRecord = try await database.record(for: CKRecord.ID(recordName: name(for: account)))
            return entry(from: record, account: account, schema: schema)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    /// Saves `value` as `account`'s contribution, or deletes it when `nil`, and returns what CloudKit saved.
    ///
    /// The record is sent whole, every field set or cleared, so no earlier fetch is needed: CloudKit lets only its
    /// creator change it, and the record has nothing a whole save could lose.
    ///
    /// - Throws: `CKError(.notAuthenticated)` when the signed-in account is no longer `account`, so a draft never goes
    ///   out under another account, which could then claim `account`'s name.
    func send(_ value: Element?, account: String) async throws -> Entry? {
        let id = CKRecord.ID(recordName: name(for: account))
        guard try await cloudContainer.userRecordID().recordName == account else { throw CKError(.notAuthenticated) }
        try Task.checkCancellation()
        guard let value else {
            do {
                _ = try await database.deleteRecord(withID: id)
            } catch let error as CKError where error.code == .unknownItem {
                // Already gone, which is what the deletion asked for.
            }
            return nil
        }
        let schema: JSONSchema = try schema()
        let record: CKRecord = try record(for: value, id: id, schema: schema)
        let saved = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys, atomically: false)
        guard let result = saved.saveResults[id] else { throw CKError(.internalError) }
        return entry(from: try result.get(), account: account, schema: schema)
    }

    /// A new record named `id` holding `value`, with every declared field without a value cleared, so saving it whole
    /// clears what `value` no longer has.
    func record(for value: Element, id: CKRecord.ID, schema: JSONSchema) throws -> CKRecord {
        do {
            let record = CKRecord(recordType: try schema.recordType(of: value), recordID: id)
            _ = try CKRecordEncoder().encode(JSONEncoder().encode(value), into: record, schema: schema, clearing: true)
            record[CKRecord.collectionField] = collection as NSString
            return record
        } catch {
            assertionFailure("PublicStorage could not encode \(Element.self): \(error)")
            throw error
        }
    }

    /// The contribution `record` holds, or `nil` when it is not one: a record belongs only at the name of the account
    /// that created it. CloudKit names the signed-in account's own records' creator `CKCurrentUserDefaultName` rather
    /// than its user record name, so that one counts as `account`.
    func entry(from record: CKRecord, account: String?, schema: JSONSchema) -> Entry? {
        guard let creator = record.creatorUserRecordID?.recordName,
              let owner = creator == CKCurrentUserDefaultName ? account : creator,
              record.recordID.recordName == name(for: owner),
              let date = record.creationDate
        else { return nil }
        do {
            let value: Element = try JSONDecoder().decode(Element.self, from: CKRecordDecoder().decode(record, schema: schema))
            return Entry(name: record.recordID.recordName, date: date, value: value)
        } catch {
            publicStorageLogger.error("Decoding \(record.recordID.recordName, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// A SHA-256 hex digest of `parts`, each prefixed with its length so no two lists share one. It is 64 ASCII
    /// characters, always a valid record name.
    private static func digest(_ parts: [String]) -> String {
        var hash = SHA256()
        for part in parts {
            hash.update(data: Data("\(part.utf8.count):".utf8))
            hash.update(data: Data(part.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

let publicStorageLogger = Logger(subsystem: "SwiftRecords", category: "PublicStorage")

extension CKRecord {
    /// The field naming the public collection a `PublicStorage` record belongs to, which its query filters on.
    static let collectionField: CKRecord.FieldKey = "SD_collection"
}
