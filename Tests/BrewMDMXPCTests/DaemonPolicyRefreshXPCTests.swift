import Foundation
import Testing

@testable import BrewMDMXPC

@Suite("daemon policy refresh XPC")
struct DaemonPolicyRefreshXPCTests {
    @Test("the request and reply carry only the correlation UUID and closed outcome")
    func closedWireContract() throws {
        let identifier = UUID()
        let request = BrewMDMDaemonPolicyRefreshXPCRequest(requestIdentifier: identifier)
        let reply = BrewMDMDaemonPolicyRefreshXPCReply(
            requestIdentifier: identifier,
            outcome: .refreshed
        )

        #expect(request.requestIdentifier == identifier)
        #expect(try BrewMDMDaemonPolicyRefreshReplyValidator.validate(reply, for: identifier) == .refreshed)
    }

    @Test("the fixed signing requirement admits containment and rejects another executable identity")
    func containmentSigningRequirementIsClosed() throws {
        let configuration = try BrewMDMDaemonPolicyRefreshLaunchConfiguration.make(
            signingInfo: SigningInfoFixture(.init(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: BrewMDMExecutableContract.daemonBundleIdentifier
            ))
        )

        #expect(configuration.clientIdentity.bundleIdentifier == String(
            BrewMDMExecutableContract.daemonBundleIdentifier.dropLast(".daemon".count)
        ) + ".containment")
        #expect(!configuration.clientIdentity.designatedRequirement.contains(BrewMDMExecutableContract.cliBundleIdentifier))

        let containmentConfiguration = try BrewMDMContainmentPolicyRefreshLaunchConfiguration.make(
            signingInfo: SigningInfoFixture(.init(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: configuration.clientIdentity.bundleIdentifier
            ))
        )
        #expect(containmentConfiguration.daemonIdentity == configuration.daemonIdentity)
    }
}

private struct SigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let value: BrewMDMSelfSigningInfo
    init(_ value: BrewMDMSelfSigningInfo) { self.value = value }
    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo { value }
}
