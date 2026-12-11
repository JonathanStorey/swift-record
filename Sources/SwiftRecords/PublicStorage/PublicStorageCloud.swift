import CloudKit
import CryptoKit
import Foundation

@MainActor
struct PublicStorageCloud<Element: Codable> {
    struct Entry: Codable {
        let name: String
        let date: Date
        let value: Element
    }

    let identity: String
    let container: CKContainer
    let storageKey: String

    init(identity: String, container: CKContainer) {
        self.identity = identity
        self.container = container
        self.storageKey = Self.digest([container.containerIdentifier ?? "", String(describing: Element.self), identity])
    }

    private var database: CKDatabase { container.publicCloudDatabase }
    private var collection: String { Self.digest([identity]) }

    func name(for account: String) -> String {
        Self.digest([String(describing: Element.self), identity, account])
    }

    func load(account: String?) async throws -> [Entry] {
        let schema = try PublicRecordSchema(Element.self)
        let query = CKQuery(recordType: schema.recordType,
                            predicate: NSPredicate(format: "%K == %@", CKEncoder.collectionField, collection))
        query.sortDescriptors = [NSSortDescriptor(key: CKRecord.SystemFieldKey.creationDate, ascending: true)]
        var page = try await database.records(matching: query)
        var entries: [String: Entry] = [:]
        while true {
            for (_, result) in page.matchResults {
                let record = try result.get()
                // Only the record at the creator's deterministic ID belongs in the collection.
                guard let creator = record.creatorUserRecordID, record.recordID.recordName == name(for: creator.recordName) else {
                    continue
                }
                entries[record.recordID.recordName] = entry(from: record, schema: schema)
            }
            guard let cursor = page.queryCursor else { break }
            try Task.checkCancellation()
            page = try await database.records(continuingMatchFrom: cursor)
        }
        if let account {
            // A direct fetch can see the user's write before the query index has caught up.
            let id = try CKEncoder().recordID(for: name(for: account))
            let record = try await record(with: id)
            entries[id.recordName] = record.flatMap { record in
                guard record.creatorUserRecordID?.recordName == account else { return nil }
                return entry(from: record, schema: schema)
            }
        }
        return Array(entries.values)
    }

    func send(_ value: Element?, account: String) async throws -> Entry? {
        let encoder = CKEncoder()
        let id = try encoder.recordID(for: name(for: account))
        let recordType = try encoder.recordType(for: Element.self)
        let existing = try await record(with: id)
        if let existing {
            guard existing.creatorUserRecordID?.recordName == account else { throw CKError(.permissionFailure) }
            guard existing.recordType == recordType else {
                throw DecodingError.typeMismatch(Element.self, .init(codingPath: [],
                    debugDescription: "The CloudKit record has type \(existing.recordType), expected \(recordType)."))
            }
        }
        guard try await container.userRecordID().recordName == account else {
            throw CKError(.notAuthenticated)
        }
        try Task.checkCancellation()

        guard let value else {
            if existing != nil {
                do {
                    _ = try await database.deleteRecord(withID: id)
                } catch let error as CKError where error.code == .unknownItem {
                    // A concurrent deletion already accomplished this write.
                }
            }
            return nil
        }

        let record = existing ?? CKRecord(recordType: recordType, recordID: id)
        let schema: PublicRecordSchema
        do {
            schema = try PublicRecordSchema(Element.self)
            try encoder.encode(value, into: record, schema: schema)
        } catch {
            let details = error as NSError
            assertionFailure("PublicStorage could not encode \(recordType) (\(details.domain) code \(details.code)).")
            throw error
        }
        record[CKEncoder.collectionField] = collection as NSString
        let result = try await database.modifyRecords(saving: [record], deleting: [], atomically: false)
        guard let saved = try result.saveResults[id]?.get() else { throw CKError(.internalError) }
        return entry(from: saved, schema: schema)
    }

    private func record(with id: CKRecord.ID) async throws -> CKRecord? {
        do {
            return try await database.record(for: id)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private func entry(from record: CKRecord, schema: PublicRecordSchema) -> Entry? {
        guard let date = record.creationDate,
              let value = try? CKDecoder().decode(Element.self, from: record, schema: schema)
        else { return nil }
        return Entry(name: record.recordID.recordName, date: date, value: value)
    }

    private static func digest(_ parts: [String]) -> String {
        var hash = SHA256()
        for part in parts {
            hash.update(data: Data("\(part.utf8.count):".utf8))
            hash.update(data: Data(part.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
