import BrewMDMProtocol
import CryptoKit
import Foundation

/// V1 and V2 retain their receipt and report sequence. V3 requires the
/// server's independent receipt check before replacing local state.
public struct HomebrewConfigurationSynchronizer: Sendable {
    public typealias Fetch = @Sendable () async throws -> Data
    public typealias Acknowledge = @Sendable (UInt64, String) async throws -> Void
    public typealias ReportEffective = @Sendable (BrewConfigurationV1) async throws -> Void

    private let store: DarwinHomebrewConfigurationStore

    public init(store: DarwinHomebrewConfigurationStore = DarwinHomebrewConfigurationStore()) {
        self.store = store
    }

    public func synchronize(
        fetch: Fetch,
        acknowledge: Acknowledge,
        reportEffective: ReportEffective
    ) async throws {
        let document = try await fetch()
        if (try? BrewConfigurationProtocolV3.decode(document)) != nil {
            try await store.applyPublicProxy(document, verify: acknowledge)
            // The poll cannot attest that any eligible child passed the
            // launch-time boundary and file checks. Do not report V3 here.
            return
        }
        try store.apply(document)
        guard case .legacy(let effective)? = try store.effective() else {
            throw HomebrewConfigurationStoreError.persistenceFailure
        }
        let canonical = try HomebrewConfigurationCodec.encode(effective)
        let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        try await acknowledge(effective.revision, digest)
        try await reportEffective(effective)
    }
}
