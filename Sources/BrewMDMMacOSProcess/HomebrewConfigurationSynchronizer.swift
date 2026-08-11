import BrewMDMProtocol
import CryptoKit
import Foundation

/// Coordinates the distinct configuration facts: acknowledgement proves the
/// complete document reached durable local storage; the subsequent effective
/// report proves the document currently projected into Homebrew children.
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
        try store.apply(document)
        guard let effective = try store.effective() else {
            throw HomebrewConfigurationStoreError.persistenceFailure
        }
        let canonical = try BrewConfigurationProtocolV1.encode(effective)
        let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        try await acknowledge(effective.revision, digest)
        try await reportEffective(effective)
    }
}
