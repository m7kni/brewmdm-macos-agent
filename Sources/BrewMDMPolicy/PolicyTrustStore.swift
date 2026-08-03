package enum PolicyTrustStoreRecord: Equatable, Sendable {
    case absent
    case valid(VerifiedPolicyState)
    case corrupt
}

package enum PolicyTrustStoreMutation<Result: Sendable>: Sendable {
    case noChange(Result)
    case replace(VerifiedPolicyState, Result)
}

package enum PolicyTrustStoreError: String, Error, Equatable, Sendable {
    case contention = "policy-state-contention"
    case persistenceFailure = "policy-state-persistence-failure"
}

package protocol PolicyTrustStore: Sendable {
    func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws -> PolicyTrustStoreMutation<Result>
    ) async throws -> Result
}
