import Foundation
import Testing
@testable import BrewMDMRootHelper
@testable import BrewMDMXPC

@Suite("root helper authority boundary")
struct BrewMDMRootHelperTests {
    @Test("helper launch requires root, its fixed signing identifier, and a Team ID")
    func launchConfigurationFailsClosed() throws {
        let signed = SigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier))
        let configuration = try BrewMDMRootHelperLaunchConfiguration.make(
            signingInfo: signed,
            effectiveUserIdentifier: 0
        )

        #expect(configuration.machServiceName.rawValue == BrewMDMExecutableContract.machServiceName)
        #expect(configuration.clientIdentity.bundleIdentifier == BrewMDMExecutableContract.cliBundleIdentifier)
        #expect(throws: BrewMDMRootHelperLaunchError.notRoot) {
            try BrewMDMRootHelperLaunchConfiguration.make(signingInfo: signed, effectiveUserIdentifier: 501)
        }
        #expect(throws: BrewMDMRootHelperLaunchError.unexpectedSelfIdentifier) {
            try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier)),
                effectiveUserIdentifier: 0
            )
        }
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidTeamIdentifier) {
            try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(.init(teamIdentifier: "wrong team", bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier)),
                effectiveUserIdentifier: 0
            )
        }
        #expect(throws: SigningInfoFixtureError.failed) {
            try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(error: SigningInfoFixtureError.failed),
                effectiveUserIdentifier: 0
            )
        }
    }

    @Test("the domain service is stateless because status is idempotent")
    func domainServiceIsStateless() {
        let authorizer = RecordingAuthorizer(result: true)
        let operation = RecordingStatusOperation()
        let service = BrewMDMRootHelperService(authorizer: authorizer, statusOperation: operation)

        #expect(service.handleStatus(for: fixturePeer) == .available)
        #expect(service.handleStatus(for: fixturePeer) == .available)

        #expect(operation.callCount == 2)
    }

    @Test("the exported service accepts one request per signed connection")
    func exportedServiceDeniesSameConnectionReplay() {
        let authorizer = RecordingAuthorizer(result: true)
        let service = BrewMDMRootHelperXPCService(
            service: BrewMDMRootHelperService(authorizer: authorizer),
            peer: fixturePeer
        )
        var replies: [BrewMDMRootHelperOutcome] = []

        service.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { replies.append($0.outcome) }
        service.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { replies.append($0.outcome) }

        #expect(replies == [.available, .denied])
        #expect(authorizer.callCount == 1)
    }

    @Test("concurrent calls admit only one request per exported service")
    func exportedServiceIsConcurrentButSingleUse() async {
        let service = BrewMDMRootHelperXPCService(
            service: BrewMDMRootHelperService(authorizer: RecordingAuthorizer(result: true)),
            peer: fixturePeer
        )
        let outcomes = ReplyOutcomes()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    service.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) {
                        outcomes.append($0.outcome)
                    }
                }
            }
        }

        #expect(outcomes.values.sorted { $0.rawValue < $1.rawValue } == [.available, .denied])
    }

    @Test("separate connection services never share a forged caller identity")
    func connectionServicesKeepTheirOwnPeerIdentity() {
        let authorizer = RecordingAuthorizer(result: true)
        let domainService = BrewMDMRootHelperService(authorizer: authorizer)
        let otherPeer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502,
            effectiveGroupIdentifier: 20,
            processIdentifier: 99,
            auditSessionIdentifier: 8
        )

        let first = BrewMDMRootHelperXPCService(service: domainService, peer: fixturePeer)
        let second = BrewMDMRootHelperXPCService(service: domainService, peer: otherPeer)
        first.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { _ in }
        second.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { _ in }

        #expect(authorizer.observedPeers == [fixturePeer, otherPeer])
    }
}

private struct SigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let result: Result<BrewMDMSelfSigningInfo, Error>

    init(_ value: BrewMDMSelfSigningInfo) {
        result = .success(value)
    }

    init(error: Error) {
        result = .failure(error)
    }

    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        try result.get()
    }
}

private enum SigningInfoFixtureError: Error {
    case failed
}

private let fixturePeer = BrewMDMTrustedPeerIdentity(
    effectiveUserIdentifier: 501,
    effectiveGroupIdentifier: 20,
    processIdentifier: 42,
    auditSessionIdentifier: 7
)

private final class RecordingAuthorizer: BrewMDMRootHelperAuthorizing, @unchecked Sendable {
    private let result: Bool
    private(set) var callCount = 0
    private(set) var observedPeers: [BrewMDMTrustedPeerIdentity] = []

    init(result: Bool) {
        self.result = result
    }

    func authorize(_ peer: BrewMDMTrustedPeerIdentity, for operation: BrewMDMRootHelperOperation) -> Bool {
        callCount += 1
        observedPeers.append(peer)
        return result
    }
}

private final class ReplyOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [BrewMDMRootHelperOutcome] = []

    func append(_ value: BrewMDMRootHelperOutcome) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }
}

private final class RecordingStatusOperation: BrewMDMRootHelperStatusPerforming, @unchecked Sendable {
    private(set) var callCount = 0

    func performStatus() -> BrewMDMRootHelperOutcome {
        callCount += 1
        return .available
    }
}
