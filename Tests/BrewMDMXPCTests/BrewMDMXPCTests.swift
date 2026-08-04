import Foundation
import Security
import Testing
@testable import BrewMDMXPC

@Suite("typed root-helper XPC contract")
struct BrewMDMXPCTests {
    @Test("only the closed status operation can be encoded")
    func onlyStatusOperationIsAccepted() throws {
        let identifier = UUID()
        let request = BrewMDMRootHelperRequest(requestIdentifier: identifier)

        let encoded = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(BrewMDMRootHelperRequest.self, from: encoded)

        #expect(decoded == request)
        #expect(BrewMDMRootHelperOperation(rawValue: "shell") == nil)
        #expect(BrewMDMRootHelperOperation(rawValue: "run") == nil)
        #expect(BrewMDMRootHelperOperation(rawValue: "path") == nil)
    }

    @Test("a substituted response is rejected before its result is used")
    func rejectsSubstitutedResponse() {
        let requested = UUID()
        let substituted = BrewMDMRootHelperReply(
            requestIdentifier: UUID(),
            outcome: .available
        )

        #expect(throws: BrewMDMRootHelperClientError.replyMismatch) {
            try BrewMDMRootHelperReplyValidator.validate(substituted, for: requested)
        }
    }

    @Test("a reply accepted for one request is rejected as replay for the next request")
    func rejectsReplayedResponse() throws {
        let originalRequest = UUID()
        let laterRequest = UUID()
        let reply = BrewMDMRootHelperReply(
            requestIdentifier: originalRequest,
            outcome: .available
        )

        #expect(try BrewMDMRootHelperReplyValidator.validate(reply, for: originalRequest) == .available)
        #expect(throws: BrewMDMRootHelperClientError.replyMismatch) {
            try BrewMDMRootHelperReplyValidator.validate(reply, for: laterRequest)
        }
    }

    @Test("a denied reply never discloses whether validation or authority failed")
    func deniedReplyIsNonEnumerating() throws {
        let identifier = UUID()
        let reply = BrewMDMRootHelperReply(requestIdentifier: identifier, outcome: .denied)

        #expect(throws: BrewMDMRootHelperClientError.denied) {
            try BrewMDMRootHelperReplyValidator.validate(reply, for: identifier)
        }
    }

    @Test("the signing requirement is generated from an exact team and bundle identity")
    func signingRequirementIsClosed() throws {
        let valid = try BrewMDMCodeSigningIdentity(
            teamIdentifier: "ABCDE12345",
            bundleIdentifier: "uk.brewmdm.test"
        )
        #expect(valid.designatedRequirement == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and identifier \"uk.brewmdm.test\"")
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidTeamIdentifier) {
            try BrewMDMCodeSigningIdentity(teamIdentifier: "bad team", bundleIdentifier: "uk.brewmdm.test")
        }
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidBundleIdentifier) {
            try BrewMDMCodeSigningIdentity(teamIdentifier: "ABCDE12345", bundleIdentifier: "../helper")
        }
    }

    @Test("self-signing inspection requests the certificate-backed team identifier")
    func selfSigningInspectionRequestsSigningInformation() {
        #expect(
            BrewMDMSecuritySelfSigningInfoProvider.signingInformationFlags.rawValue
                == kSecCSSigningInformation
        )
    }

    @Test("the Mach service name cannot be a path or launch argument")
    func machServiceNameIsClosed() throws {
        let valid = try BrewMDMRootHelperMachServiceName("uk.brewmdm.root-helper")
        #expect(valid.rawValue == "uk.brewmdm.root-helper")
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidMachServiceName) {
            try BrewMDMRootHelperMachServiceName("/tmp/helper")
        }
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidMachServiceName) {
            try BrewMDMRootHelperMachServiceName("uk.brewmdm helper")
        }
    }

    @Test("the XPC bridge carries only a request identifier, never a path or descriptor")
    func bridgeHasNoFileSystemOrDescriptorInput() throws {
        let identifier = UUID()
        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMRootHelperXPCRequest(requestIdentifier: identifier),
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)

        #expect(decoded.requestIdentifier == identifier)
    }

    @Test("only one terminal resolution wins when reply and death race")
    func responseResolutionIsSingleShot() async {
        let gate = BrewMDMRootHelperSingleResolution()
        let outcomes = ResolutionOutcomes()

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                if gate.claim() { outcomes.append(.available) }
            }
            group.addTask {
                if gate.claim() { outcomes.append(.denied) }
            }
        }

        #expect(outcomes.values.count == 1)
    }
}

private final class ResolutionOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [BrewMDMRootHelperOutcome] = []

    func append(_ value: BrewMDMRootHelperOutcome) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }
}
