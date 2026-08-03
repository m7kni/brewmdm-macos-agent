import Foundation

package actor InMemoryPolicyTrustStore: PolicyTrustStore {
    private var encodedRecord: Data?
    private var nextFailure: PolicyTrustStoreError?

    package init() {
        encodedRecord = nil
    }

    package init(initialState: VerifiedPolicyState) throws {
        encodedRecord = try VerifiedPolicyStateCodec.encode(initialState)
    }

    package init(corruptRecordForTesting: Data) {
        encodedRecord = corruptRecordForTesting
    }

    package func failNextTransaction(with error: PolicyTrustStoreError) {
        nextFailure = error
    }

    package func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws -> PolicyTrustStoreMutation<Result>
    ) async throws -> Result {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        let record: PolicyTrustStoreRecord
        if let encodedRecord {
            do {
                record = .valid(try VerifiedPolicyStateCodec.decode(encodedRecord))
            } catch {
                record = .corrupt
            }
        } else {
            record = .absent
        }

        switch try body(record) {
        case .noChange(let result):
            return result
        case .replace(let successor, let result):
            let completeRecord: Data
            do {
                completeRecord = try VerifiedPolicyStateCodec.encode(successor)
            } catch {
                throw PolicyTrustStoreError.persistenceFailure
            }
            encodedRecord = completeRecord
            return result
        }
    }

    package func encodedRecordForTesting() -> Data? {
        encodedRecord
    }
}
