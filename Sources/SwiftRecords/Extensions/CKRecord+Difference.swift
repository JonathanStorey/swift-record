public import CloudKit

extension CKRecord {
    /// The record that turns `base` into this one: this record's system fields with only the keys whose values
    /// differ from `base` set, and a key `base` has but this record lacks set to `nil`, so saving it sends only
    /// what changed. Encrypted keys are compared and set in `encryptedValues`.
    public func difference(from base: CKRecord) -> CKRecord {
        let difference = CKRecord(systemFields: systemFields)
        let encrypted = Set(encryptedValues.allKeys()).union(base.encryptedValues.allKeys())
        for key in Set(allKeys()).union(base.allKeys()).subtracting(encrypted) {
            let value = object(forKey: key)
            guard !Self.isEqual(value, base.object(forKey: key)) else { continue }
            difference.setObject(value, forKey: key)
        }
        for key in encrypted {
            let value = encryptedValues.object(forKey: key)
            guard !Self.isEqual(value, base.encryptedValues.object(forKey: key)) else { continue }
            difference.encryptedValues.setObject(value, forKey: key)
        }
        return difference
    }
}

private extension CKRecord {
    /// Whether two field values are equal, with two missing values equal.
    static func isEqual(_ lhs: (any __CKRecordObjCValue)?, _ rhs: (any __CKRecordObjCValue)?) -> Bool {
        switch (lhs as? NSObject, rhs as? NSObject) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs.isEqual(rhs)
        default: false
        }
    }
}
