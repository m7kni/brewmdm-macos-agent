import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport

private let instanceID = "123e4567-e89b-42d3-a456-426614174000"
private let claimID = "123e4567-e89b-42d3-a456-426614174001"
private let deviceID = "123e4567-e89b-42d3-a456-426614174002"
private let keyID = "123e4567-e89b-42d3-a456-426614174003"
private let unixTime: UInt64 = 1_785_751_200
private let stagedToken = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
private let newerToken = Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes)
private let otherToken = Data(repeating: 11, count: DeviceAuthenticationV2Limits.credentialBytes)

private let tokenSource = #""enrollmentTokenSource":"file""#
private let profileSource = #""enrollmentTokenSource":"profile""#
/// The keys that a Mac set up for the retired one-use flow still has in its configuration.
private let retiredCoordinate = #""instanceId":"11111111-1111-4111-8111-111111111111","#
    + #""authorizationId":"22222222-2222-4222-8222-222222222222""#

/// Files that agents before the single token flow left in the custody directory.
private let retiredRecords = [
    "enrolment-transition.v1", "preauthorised-prepare-binding.v1",
    "preauthorised-zero-use-terminal.v1", ".preauthorised-prepare-binding.v1.lock",
    "enrollment-response-trust.v1", ".enrollment-response-trust.v1.lock",
]

@Suite("one-device token enrolment")
struct OneDeviceTokenEnrollmentTests {
    @Test(
        "a staged one-device token enrols through the claim route and nothing else",
        arguments: [tokenSource, retiredCoordinate]
    )
    func stagedTokenUsesTheClaimRoute(_ tokenKeys: String) async throws {
        let mac = try EnrollingMac(tokenKeys: tokenKeys)
        let transport = ClaimRouteTransport()
        let custodian = mac.custodian(transport)

        try await custodian.establishSession()

        #expect(await transport.steps == ["claim", "proof", "challenge", "completion"])
        #expect(await custodian.hasActiveSession())
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
        let binding = try mac.bindingStore.read(verifyingWith: FixedSigningKey().publicBytes)
        #expect(binding.deviceID == deviceID)
        #expect(binding.approvalProvenance == .organisationalAuthorisation)
        let record = try Data(contentsOf: mac.bindingFile)
        let stored = try DeviceEnrollmentBindingProtocolV5.openRecord(
            record, publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(FixedSigningKey().publicBytes),
            context: .init(origin: "https://brewmdm.uk", platform: "macos", deviceIdentityCustody: "system-keychain-root-helper/v1")
        )
        #expect(stored.claimId == claimID)
        #expect(stored.approvalSource == "preauthorized")
        let restarted = ClaimRouteTransport()
        try await mac.custodian(restarted).establishSession()
        #expect(await restarted.steps.isEmpty)
        #expect(try Data(contentsOf: mac.bindingFile) == record)
    }

    @Test("a matching replay without a credential still binds the device and starts a session")
    func acceptsMatchingReplay() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let transport = ClaimRouteTransport(replay: true)
        let custodian = mac.custodian(transport, sleep: { _ in })
        try await custodian.establishSession()
        #expect(await transport.steps == ["claim", "proof", "challenge", "completion", "completion"])
        #expect(await custodian.hasActiveSession())
        let stored = try mac.bindingStore.read(verifyingWith: FixedSigningKey().publicBytes)
        #expect(stored.bindingV5?.claimId == claimID)
    }

    @Test("a different claim cannot authorise a session, even on completion replay", arguments: [false, true])
    func refusesAnotherClaim(_ replay: Bool) async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let transport = ClaimRouteTransport(otherClaim: true, replay: replay)
        let custodian = mac.custodian(transport, sleep: { _ in }, whenInteractive: { throw CancellationError() })
        await #expect(throws: CancellationError.self) { try await custodian.establishSession() }
        let attempts = await transport.steps.filter { $0 == "completion" }
        #expect(attempts.count == (replay ? 2 : 1))
        #expect(await !custodian.hasActiveSession())
        #expect(!FileManager.default.fileExists(atPath: mac.bindingFile.path))
    }

    @Test("a refused v5 file is not an invitation to enrol again")
    func corruptBindingStopsEnrolment() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        try await mac.custodian(ClaimRouteTransport()).establishSession()
        let record = try Data(contentsOf: mac.bindingFile)
        for invalid in [record + Data([0]), Data(record.dropLast()), Data(repeating: 0, count: 2049)] {
            try invalid.write(to: mac.bindingFile)
            let transport = ClaimRouteTransport()
            await #expect(throws: (any Error).self) { try await mac.custodian(transport).establishSession() }
            #expect(await transport.steps.isEmpty)
            #expect(try Data(contentsOf: mac.bindingFile) == invalid)
        }
    }

    @Test("a v5-bound Mac resumes without configuration and still rejects a mismatched configured origin")
    func v5WithoutConfigurationResumesFromVerifiedBinding() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let running = mac.custodian(ClaimRouteTransport())
        try await running.establishSession()
        let record = try Data(contentsOf: mac.bindingFile)
        try mac.removeConfiguration()

        // Already-running daemon keeps reporting after onboarding configuration is removed.
        let reporting = try await running.verifiedReportingContext()
        #expect(reporting.origin.absoluteString == "https://brewmdm.uk")
        #expect(reporting.binding.bindingV5?.claimId == claimID)

        // Restarted daemon restores its session from the verified v5 binding without configuration.
        let resumedStatus = RecordedStatus()
        let unconfiguredTransport = ClaimRouteTransport()
        let resumedCustodian = mac.custodian(unconfiguredTransport, statusUpdater: resumedStatus)
        try await resumedCustodian.establishSession()
        #expect(await unconfiguredTransport.steps.isEmpty)
        #expect(await resumedCustodian.hasActiveSession())
        #expect(resumedStatus.states == [.enrolled])
        #expect(try Data(contentsOf: mac.bindingFile) == record)

        // A later configuration pointing to another origin still fails closed.
        try mac.configure(origin: "https://other.example.test", tokenKeys: "")
        let mismatchedStatus = RecordedStatus()
        let mismatchedTransport = ClaimRouteTransport()
        let mismatchedCustodian = mac.custodian(mismatchedTransport, statusUpdater: mismatchedStatus)
        await #expect(throws: BrewMDMEnrollmentBindingError.corrupt) {
            try await mismatchedCustodian.establishSession()
        }
        #expect(await mismatchedTransport.steps.isEmpty)
        #expect(await !mismatchedCustodian.hasActiveSession())
        #expect(mismatchedStatus.states == [.failedClosed])
    }

    @Test("coexisting v4 and v5 binding files fail closed through the custodian")
    func v4AndV5ConflictFailsClosedThroughCustodian() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        try await mac.custodian(ClaimRouteTransport()).establishSession()
        try mac.placeLegacyV4File(Data("coexisting-v4".utf8))
        let v5Record = try Data(contentsOf: mac.bindingFile)
        let v4Record = try Data(contentsOf: mac.legacyV4BindingFile)

        let status = RecordedStatus()
        let transport = ClaimRouteTransport()
        let custodian = mac.custodian(transport, statusUpdater: status)
        await #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try await custodian.establishSession()
        }
        #expect(await transport.steps.isEmpty)
        #expect(await !custodian.hasActiveSession())
        #expect(status.states == [.failedClosed])
        #expect(try Data(contentsOf: mac.bindingFile) == v5Record)
        #expect(try Data(contentsOf: mac.legacyV4BindingFile) == v4Record)
    }

    @Test("a v4-bound Mac restarts through the custodian with and without configuration without rewriting to v5")
    func v4BoundMacRestartsThroughCustodian() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let signingKey = FixedSigningKey()
        let v4Binding = try BrewMDMEnrollmentBinding(
            origin: "https://brewmdm.uk", instanceID: instanceID, deviceID: deviceID, keyID: keyID,
            keyFingerprint: Data(SHA256.hash(data: signingKey.publicBytes)),
            deviceAuthorityVersion: 1, expectedPolicyKeyEpoch: 1,
            platform: "macos", homebrewPrefix: "/opt/homebrew", approvalProvenance: .interactive
        )
        let message = try mac.bindingStore.signingMessage(for: v4Binding)
        let signature = try await signingKey.sign(message, purpose: .deviceEnrollmentCommitmentV1)
        try mac.bindingStore.persist(v4Binding, signature: signature, verifyingWith: signingKey.publicBytes)
        let v4Record = try Data(contentsOf: mac.legacyV4BindingFile)

        let configuredTransport = ClaimRouteTransport()
        let configuredCustodian = mac.custodian(configuredTransport)
        try await configuredCustodian.establishSession()
        #expect(await configuredTransport.steps.isEmpty)
        #expect(await configuredCustodian.hasActiveSession())
        #expect(try Data(contentsOf: mac.legacyV4BindingFile) == v4Record)
        #expect(!FileManager.default.fileExists(atPath: mac.bindingFile.path))

        try mac.removeConfiguration()
        let configlessTransport = ClaimRouteTransport()
        let configlessCustodian = mac.custodian(configlessTransport)
        try await configlessCustodian.establishSession()
        #expect(await configlessTransport.steps.isEmpty)
        #expect(await configlessCustodian.hasActiveSession())
        #expect(try Data(contentsOf: mac.legacyV4BindingFile) == v4Record)
        #expect(!FileManager.default.fileExists(atPath: mac.bindingFile.path))
    }

    // Nil is a response that never arrived.
    @Test(
        "a staged token enrols after a first claim answer that is not a refusal",
        arguments: [nil, 400, 401, 403, 404, 409, 429, 500, 502, 503, 504] as [Int?]
    )
    func unclearClaimAnswerStillEnrols(_ status: Int?) async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let transport = ClaimRouteTransport(firstClaimAnswer: {
            guard let status else { throw EnrollmentHTTPTransportError.transportFailedPostDispatch }
            return EnrollmentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())
        })
        let heldDuringWait = Mutex<[Bool]>([])
        let custodian = mac.custodian(transport, sleep: { [held = mac.stagedTokenIsHeld] _ in
            heldDuringWait.withLock { $0.append(held()) }
        })

        try await custodian.establishSession()

        #expect(await transport.steps == ["claim", "claim", "proof", "challenge", "completion"])
        #expect(heldDuringWait.withLock { $0 } == [true])
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
        let binding = try mac.bindingStore.read(verifyingWith: FixedSigningKey().publicBytes)
        #expect(binding.approvalProvenance == .organisationalAuthorisation)
    }

    @Test("a token enrolment that stopped during a proof outage goes on after a restart")
    func proofOutageSurvivesARestart() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let outage = ClaimRouteTransport(proofFailures: 1)

        // The fixture stops at the first wait, as a daemon that is told to stop does.
        await #expect(throws: CancellationError.self) { try await mac.custodian(outage).establishSession() }

        #expect(await outage.steps == ["claim", "proof"])
        try #require(mac.custodyHolds("pre-authorisation.v1"))

        let restored = ClaimRouteTransport()
        try await mac.custodian(restored).establishSession()

        #expect(await restored.steps == ["claim", "proof", "challenge", "completion"])
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("a token that replaces one with an unanswered claim is the one that enrols the Mac")
    func newerTokenTakesOverFromAnUnansweredClaim() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        try mac.stage(newerToken)
        // The five tries of the first claim's proof all fail.
        let transport = ClaimRouteTransport(proofFailures: 5, tokens: [stagedToken, newerToken])
        let installed = Mutex<[BrewMDMPreauthorisationHandoffOutcome]>([])
        let custodian = mac.custodian(transport, sleep: { _ in }, whenInteractive: { [handoff = mac.handoff] in
            let outcome = try handoff.install()
            installed.withLock { $0.append(outcome) }
        })

        try await custodian.establishSession()

        #expect(installed.withLock { $0 } == [.replaced])
        #expect(await transport.claimedTokens == [stagedToken, newerToken])
        #expect(await custodian.hasActiveSession())
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test(
        "a token that a profile delivers later replaces one with an unanswered claim",
        arguments: [profileSource, tokenSource]
    )
    func newerProfileTokenTakesOver(_ firstSource: String) async throws {
        let mac = try EnrollingMac(tokenKeys: firstSource)
        let profileToken = Mutex(stagedToken)
        // The five tries of the first claim's proof all fail.
        let transport = ClaimRouteTransport(proofFailures: 5, tokens: [stagedToken, newerToken])
        let custodian = mac.custodian(
            transport, sleep: { _ in }, profileToken: { profileToken.withLock { $0 } },
            whenInteractive: { [mac] in
                profileToken.withLock { $0 = newerToken }
                try mac.configure(tokenKeys: profileSource)
            }
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [stagedToken, newerToken])
        #expect(await custodian.hasActiveSession())
        // A file that a claim used does not stay behind when a profile takes its place.
        #expect(mac.custodyHolds("pre-authorisation.v1") == (firstSource == profileSource))
    }

    @Test("sharing the initial token read does not block proof of the claim")
    func inheritedTokenReadAllowsProof() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let transport = ClaimRouteTransport()
        let inherited = Mutex<Int32?>(nil)
        defer { inherited.withLock { if let copy = $0 { _ = close(copy) } } }
        let custodian = mac.custodian(transport, beforeTokenLock: { descriptor in
            try inherited.withLock { copy in
                guard copy == nil else { return }
                let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
                try #require(duplicate >= 0)
                copy = duplicate
            }
        })

        try await custodian.establishSession()

        #expect(await transport.steps == ["claim", "proof", "challenge", "completion"])
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("an inherited proof descriptor cannot block the next token", arguments: [tokenSource, profileSource])
    func inheritedProofDescriptorAllowsReplacement(_ replacement: String) async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        if replacement == tokenSource { try mac.stage(newerToken) }
        let transport = ClaimRouteTransport(proofFailures: 5, tokens: [stagedToken, newerToken])
        let opens = Mutex(0)
        let inherited = Mutex<Int32?>(nil)
        @Sendable func closeCopy() {
            inherited.withLock { copy in
                if let descriptor = copy { _ = close(descriptor) }
                copy = nil
            }
        }
        defer { closeCopy() }
        let custodian = mac.custodian(
            transport, sleep: { _ in }, profileToken: { newerToken },
            whenInteractive: {
                // Proof retries have ended, but a child has yet to exec.
                guard inherited.withLock({ $0 != nil }) else {
                    Issue.record("Expected the first proof descriptor to be shared")
                    throw CancellationError()
                }
                if replacement == tokenSource {
                    let outcome = try mac.handoff.install()
                    closeCopy()
                    #expect(outcome == .replaced)
                } else {
                    try mac.configure(tokenKeys: profileSource)
                }
            },
            beforeTokenLock: { descriptor in
                // The first open reads the token. The second holds it through proof.
                let isProof = opens.withLock { count in count += 1; return count == 2 }
                if isProof {
                    let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
                    try #require(copy >= 0)
                    inherited.withLock { $0 = copy }
                }
            }
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [stagedToken, newerToken])
        #expect(await custodian.hasActiveSession())
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("a newer profile token ends the approval wait that followed an unanswered claim")
    func newerProfileTokenEndsTheApprovalWait() async throws {
        let mac = try EnrollingMac(tokenKeys: profileSource)
        let profileToken = Mutex(stagedToken)
        // The five tries of the first claim's proof all fail.
        let transport = ClaimRouteTransport(proofFailures: 5, tokens: [stagedToken, newerToken])
        let waiting = WaitingForApproval()
        let custodian = mac.custodian(
            transport, sleep: { _ in }, profileToken: { profileToken.withLock { $0 } },
            whenInteractive: { profileToken.withLock { $0 = newerToken } }, waiting: waiting
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [stagedToken, newerToken])
        #expect(waiting.polls.withLock { $0 } == 1)
        #expect(await custodian.hasActiveSession())
    }

    @Test("a token file that is selected later replaces a profile token with an unanswered claim")
    func newerFileTokenTakesOverFromAProfile() async throws {
        let mac = try EnrollingMac(tokenKeys: profileSource)
        try mac.stage(newerToken)
        // The five tries of the first claim's proof all fail.
        let transport = ClaimRouteTransport(proofFailures: 5, tokens: [stagedToken, newerToken])
        let custodian = mac.custodian(
            transport, sleep: { _ in }, profileToken: { stagedToken },
            whenInteractive: { [mac] in
                try mac.handoff.install()
                try mac.configure(tokenKeys: tokenSource)
            }
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [stagedToken, newerToken])
        #expect(await custodian.hasActiveSession())
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("a profile token that takes over leaves a newer token file that nothing has claimed with")
    func profileTakeoverKeepsANewerFile() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        try mac.stage(newerToken)
        let transport = ClaimRouteTransport(proofFailures: 5, tokens: [stagedToken, newerToken, otherToken])
        let custodian = mac.custodian(
            transport, sleep: { _ in }, profileToken: { otherToken },
            whenInteractive: { [mac] in
                try mac.handoff.install()
                try mac.configure(tokenKeys: profileSource)
            }
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [stagedToken, otherToken])
        #expect(mac.tokenInCustody() == newerToken)
    }

    @Test("a profile token that arrives after the proof was accepted does not replace that claim")
    func provedClaimOutlivesANewerProfileToken() async throws {
        let mac = try EnrollingMac(tokenKeys: profileSource)
        let profileToken = Mutex(stagedToken)
        // The proof is accepted, then all five tries of the completion fail.
        let transport = ClaimRouteTransport(challengeFailures: 5, tokens: [stagedToken, newerToken])
        let custodian = mac.custodian(
            transport, sleep: { _ in }, profileToken: { profileToken.withLock { $0 } },
            whenInteractive: { profileToken.withLock { $0 = newerToken } }
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [stagedToken])
        #expect(await transport.steps.suffix(2) == ["challenge", "completion"])
        #expect(await custodian.hasActiveSession())
    }

    @Test("a profile token that the server refused does not replace an unanswered claim")
    func refusedProfileTokenDoesNotTakeOver() async throws {
        let mac = try EnrollingMac(tokenKeys: profileSource)
        let transport = ClaimRouteTransport(
            firstClaimAnswer: {
                EnrollmentHTTPResponse(statusCode: 403, retryAfter: nil, body: Data(
                    #"{"messageType":"preauthorized-claim-refused","protocolVersion":2,"reason":"authorization-refused"}"#.utf8
                ))
            },
            proofFailures: 5, tokens: [otherToken, stagedToken]
        )
        // The configuration names the token file after the refusal, and the profile again once
        // the file's claim has no answer (taken from the end). A third fallback means that this claim was dropped.
        let sources = Mutex([profileSource, tokenSource])
        let custodian = mac.custodian(
            transport, sleep: { _ in }, profileToken: { otherToken },
            whenInteractive: { [mac] in
                guard let next = sources.withLock({ $0.popLast() }) else {
                    throw CancellationError()
                }
                try mac.configure(tokenKeys: next)
            }
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [otherToken, stagedToken])
        #expect(await custodian.hasActiveSession())
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("the staged token is locked against replacement while its claim is proved")
    func claimLocksTheStagedToken() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let lockedDuringProof = Mutex<[Bool]>([])
        let custodian = mac.custodian(
            ClaimRouteTransport(proofFailures: 1), sleep: { [locked = mac.stagedTokenIsLocked] _ in
                lockedDuringProof.withLock { $0.append(locked()) }
            }
        )

        try await custodian.establishSession()

        #expect(lockedDuringProof.withLock { $0 } == [true])
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("a token replaced as its claim is about to be held is claimed instead of the earlier one")
    func tokenReplacedBeforeTheHoldTakesOver() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        try mac.stage(newerToken)
        let transport = ClaimRouteTransport(tokens: [stagedToken, newerToken])
        let locks = Mutex(0)
        let custodian = mac.custodian(
            transport, sleep: { _ in }, whenInteractive: {},
            beforeTokenLock: { [handoff = mac.handoff] _ in
                // The first lock reads the token to claim with. The second holds it for the proof.
                let isHold = locks.withLock { count in
                    count += 1
                    return count == 2
                }
                if isHold { try handoff.install() }
            }
        )

        try await custodian.establishSession()

        #expect(await transport.claimedTokens == [stagedToken, newerToken])
        #expect(await transport.steps == ["claim", "claim", "proof", "challenge", "completion"])
        #expect(await custodian.hasActiveSession())
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("a claim whose token file kept changing is kept and proved with the next claim")
    func busyTokenFileKeepsTheClaim() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let transport = ClaimRouteTransport()
        let locks = Mutex(0)
        let custodian = mac.custodian(
            transport, sleep: { _ in }, whenInteractive: {},
            beforeTokenLock: { [file = mac.stagedTokenFile] _ in
                // The first lock reads the token. Every try to hold it for the first proof finds a new file.
                let count = locks.withLock { count in
                    count += 1
                    return count
                }
                let attempts = DarwinBrewMDMPreauthorisationCustodyContract.tokenLockAttempts
                if (2 ... attempts + 1).contains(count) { try replaceWithCopy(file) }
            }
        )

        try await custodian.establishSession()

        #expect(await transport.steps == ["claim", "proof", "challenge", "completion"])
        #expect(await custodian.hasActiveSession())
        #expect(!mac.custodyHolds("pre-authorisation.v1"))
    }

    @Test("an enrolled Mac that still holds retired files and configuration starts normally")
    func enrolledMacWithRetiredStateResumes() async throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        try await mac.custodian(ClaimRouteTransport()).establishSession()
        try mac.configure(tokenKeys: retiredCoordinate)
        for name in retiredRecords { try mac.placeInCustody(name, Data("retired".utf8)) }

        let transport = ClaimRouteTransport()
        let restarted = mac.custodian(transport)
        try await restarted.establishSession()

        #expect(await restarted.hasActiveSession())
        #expect(await transport.steps.isEmpty)
        #expect(retiredRecords.allSatisfy(mac.custodyHolds))
    }

    // An empty source is a file that takes no token at all.
    @Test(
        "a profile token that the local file leaves unused is said once",
        arguments: [("", 1), (tokenSource, 1), (profileSource, 0)]
    )
    func unusedProfileTokenIsSaid(_ tokenKeys: String, _ expected: Int) async throws {
        let mac = try EnrollingMac(tokenKeys: tokenKeys)
        let logger = EndpointLogRecorder()
        let waits = Mutex(0)
        let custodian = mac.custodian(
            ClaimRouteTransport(),
            // Three tries of the interactive claim, then the daemon is told to stop.
            sleep: { _ in
                guard waits.withLock({ $0 += 1; return $0 < 3 }) else { throw CancellationError() }
            },
            profileToken: { stagedToken }, whenInteractive: {}, logger: logger
        )

        if tokenKeys.isEmpty {
            await #expect(throws: CancellationError.self) { try await custodian.establishSession() }
        } else {
            try await custodian.establishSession()
        }

        let said = logger.records.filter { $0.event.rawValue == "enrollment-profile-token-unused" }
        #expect(said.count == expected)
    }

    @Test("installing the package drops retired custody files and keeps the staged token")
    func installDropsRetiredCustody() throws {
        let mac = try EnrollingMac(tokenKeys: tokenSource)
        let leftovers = retiredRecords + retiredRecords.map { ".\($0).tmp.\(UUID().uuidString)" }
        for name in leftovers { try mac.placeInCustody(name, Data("retired".utf8)) }
        try mac.placeInCustody("unrelated", Data("kept".utf8))

        for _ in 0 ..< 2 { try mac.handoff.install() }

        #expect(leftovers.filter(mac.custodyHolds) == [])
        #expect(mac.custodyHolds("pre-authorisation.v1"))
        #expect(mac.custodyHolds("unrelated"))
    }
}

/// Real configuration, custody and binding files owned by the test user. Production
/// ownership and the live server are not exercised here.
private final class EnrollingMac: Sendable {
    private let root: URL
    var bindingFile: URL { root.appending(path: "home/enrollment-binding.v5") }
    var legacyV4BindingFile: URL { root.appending(path: "home/enrollment-binding.v4") }
    private var custody: URL { root.appending(path: "custody") }
    private var configuration: URL { root.appending(path: "enrollment.v1.json") }

    init(tokenKeys: String) throws {
        root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-one-device-\(UUID().uuidString)", directoryHint: .isDirectory)
        for (name, mode) in [("", 0o700), ("custody", 0o1770), ("home", 0o700)] as [(String, mode_t)] {
            let directory = name.isEmpty ? root : root.appending(path: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try own(directory, mode: mode)
        }
        try configure(tokenKeys: tokenKeys)
        try placeInCustody("pre-authorisation.v1", Data(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(stagedToken).utf8
        ))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func configure(origin: String = "https://brewmdm.uk", tokenKeys: String) throws {
        let fields = #""origin":"\#(origin)","proposedDeviceName":"Build Mac","#
            + #""proposedPlacement":"engineering/macos""#
        let entries = [fields, tokenKeys].filter { !$0.isEmpty }.joined(separator: ",")
        try Data("{\(entries)}".utf8).write(to: configuration)
        try own(configuration, mode: 0o644)
    }

    func removeConfiguration() throws {
        try FileManager.default.removeItem(at: configuration)
    }

    func placeLegacyV4File(_ data: Data) throws {
        try data.write(to: legacyV4BindingFile)
        try own(legacyV4BindingFile, mode: 0o600)
    }

    func placeInCustody(_ name: String, _ data: Data) throws {
        let file = custody.appending(path: name)
        try data.write(to: file)
        try own(file, mode: 0o600)
    }

    /// Stages a token for the next install, as a deployment tool does.
    func stage(_ token: Data) throws {
        let staging = root.appending(path: "staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try own(staging, mode: 0o700)
        let file = staging.appending(path: "pre-authorisation.v1")
        try Data(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(token).utf8).write(to: file)
        try own(file, mode: 0o600)
    }

    func custodyHolds(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: custody.appending(path: name).path)
    }

    /// The token that the file in custody holds, or nil when there is none.
    func tokenInCustody() -> Data? {
        guard let text = try? String(contentsOf: custody.appending(path: "pre-authorisation.v1"), encoding: .utf8)
        else { return nil }
        return try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            text, expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
        )
    }

    var stagedTokenFile: URL { custody.appending(path: "pre-authorisation.v1") }

    /// Reads the staged token's presence without holding this fixture.
    var stagedTokenIsHeld: @Sendable () -> Bool {
        let path = custody.appending(path: "pre-authorisation.v1").path
        return { FileManager.default.fileExists(atPath: path) }
    }

    /// Whether another process, such as the installer, would find the staged token locked.
    var stagedTokenIsLocked: @Sendable () -> Bool {
        let path = custody.appending(path: "pre-authorisation.v1").path
        return {
            let descriptor = open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return false }
            defer { _ = close(descriptor) }
            return flock(descriptor, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
        }
    }

    private func own(_ url: URL, mode: mode_t) throws {
        guard chown(url.path, geteuid(), getegid()) == 0, chmod(url.path, mode) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    var bindingStore: DarwinBrewMDMEnrollmentBindingStore {
        DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: root.appending(path: "home").path,
            expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            configuration: DarwinBrewMDMEnrollmentConfigurationReader(
                testPath: configuration.path, expectedOwnerID: geteuid(),
                expectedGroupID: getegid(), expectedMode: 0o644)
        )
    }

    var handoff: DarwinBrewMDMPreauthorisationHandoff {
        DarwinBrewMDMPreauthorisationHandoff(
            testSourcePath: root.appending(path: "staging/pre-authorisation.v1").path,
            testTargetPath: custody.appending(path: "pre-authorisation.v1").path,
            sourceParentOwner: geteuid(), sourceParentGroup: getegid(), sourceParentMode: 0o700,
            sourceOwner: geteuid(), sourceGroup: getegid(),
            targetParentOwner: geteuid(), targetParentGroup: getegid(), targetParentMode: 0o1770,
            targetOwner: geteuid(), targetGroup: getegid()
        )
    }

    func custodian(
        _ transport: ClaimRouteTransport,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { _ in throw CancellationError() },
        profileToken: @escaping @Sendable () -> Data? = { nil },
        whenInteractive: (@Sendable () throws -> Void)? = nil,
        beforeTokenLock: @escaping @Sendable (Int32) throws -> Void = { _ in },
        waiting: WaitingForApproval? = nil,
        logger: any BrewMDMEndpointLogging = BrewMDMDiscardingEndpointLogger()
    ) -> BrewMDMEnrollmentCustodian {
        BrewMDMEnrollmentCustodian(
            configurationReader: DarwinBrewMDMEnrollmentConfigurationReader(
                testPath: configuration.path, expectedOwnerID: geteuid(),
                expectedGroupID: getegid(), expectedMode: 0o644
            ),
            keyProvider: FixedKeyProvider(),
            enrollmentStarter: ClaimRouteStarter(
                transport: transport, whenInteractive: whenInteractive, waiting: waiting
            ),
            preauthorisationConsumer: DarwinBrewMDMPreauthorisationConsumer(
                testPath: custody.appending(path: "pre-authorisation.v1").path,
                parentOwner: geteuid(), parentGroup: getegid(), parentMode: 0o1770,
                fileOwner: geteuid(), fileGroup: getegid(), beforeTokenLock: beforeTokenLock
            ),
            bindingStore: bindingStore, sessionMinter: FixedSessionMinter(),
            statusUpdater: DiscardedStatus(), logger: logger, sleep: sleep,
            managedEnrollmentToken: { _ in profileToken() }
        )
    }

    func custodian(
        _ transport: ClaimRouteTransport,
        statusUpdater: any BrewMDMDaemonStatusUpdating
    ) -> BrewMDMEnrollmentCustodian {
        BrewMDMEnrollmentCustodian(
            configurationReader: DarwinBrewMDMEnrollmentConfigurationReader(
                testPath: configuration.path, expectedOwnerID: geteuid(),
                expectedGroupID: getegid(), expectedMode: 0o644
            ),
            keyProvider: FixedKeyProvider(),
            enrollmentStarter: ClaimRouteStarter(
                transport: transport, whenInteractive: nil, waiting: nil
            ),
            preauthorisationConsumer: DarwinBrewMDMPreauthorisationConsumer(
                testPath: custody.appending(path: "pre-authorisation.v1").path,
                parentOwner: geteuid(), parentGroup: getegid(), parentMode: 0o1770,
                fileOwner: geteuid(), fileGroup: getegid(), beforeTokenLock: { _ in }
            ),
            bindingStore: bindingStore, sessionMinter: FixedSessionMinter(),
            statusUpdater: statusUpdater, logger: BrewMDMDiscardingEndpointLogger(),
            sleep: { _ in throw CancellationError() }, managedEnrollmentToken: { _ in nil }
        )
    }
}

/// Runs the production claim client against the synthetic server below.
private struct ClaimRouteStarter: BrewMDMEnrollmentStarting {
    let transport: ClaimRouteTransport
    /// What happens on the Mac when the daemon falls back. The interactive claim itself then
    /// fails, unless `waiting` stands in for one.
    let whenInteractive: (@Sendable () throws -> Void)?
    var waiting: WaitingForApproval?

    func beginManaged(
        configuration: BrewMDMEnrollmentConfiguration, signingKey: any DeviceIdentitySigningKey, token: Data
    ) async throws -> any BrewMDMPendingEnrollment {
        try await InteractiveDeviceEnrollmentClient(
            origin: configuration.origin, signingKey: signingKey, transport: transport,
            platformPrefixValidator: CurrentPlatformValidator(), unixSeconds: { unixTime },
            idempotencyKey: { "one-device-operation-0001" }
        ).beginManaged(
            token: token, proposedDeviceName: configuration.proposedDeviceName,
            proposedPlacement: configuration.proposedPlacement
        )
    }

    func begin(
        configuration _: BrewMDMEnrollmentConfiguration, signingKey _: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        guard let whenInteractive else {
            Issue.record("a staged one-device token must enrol through the claim route")
            throw CancellationError()
        }
        try whenInteractive()
        if let waiting { return waiting }
        throw EnrollmentTransportError.retryable(.preapproval)
    }
}

/// An interactive claim that nobody approves. It lapses after a few polls.
private final class WaitingForApproval: BrewMDMPendingEnrollment {
    let polls = Mutex(0)

    func provePreapproval() async throws {}

    func complete() async throws -> EnrollmentResult {
        let poll = polls.withLock { polls in
            polls += 1
            return polls
        }
        throw poll < 4 ? EnrollmentTransportError.retryable(.completion) : EnrollmentTransportError.terminal
    }
}

/// A synthetic server for one claim. It checks the token and each signed proof's
/// shape through the protocol package, not a live server transaction.
private actor ClaimRouteTransport: EnrollmentHTTPTransport {
    private(set) var steps = [String]()
    private var firstClaimAnswer: (@Sendable () throws -> EnrollmentHTTPResponse)?
    /// How many proofs get a 503 before one is accepted.
    private var proofFailures: Int
    /// How many completion challenges get a 503 before one is issued.
    private var challengeFailures: Int
    private let tokens: [Data]
    private let otherClaim: Bool
    private let replay: Bool
    private var commitment: DeviceEnrollmentCommitmentSignedEnvelopeV2?
    private(set) var claimedTokens = [Data]()

    init(
        firstClaimAnswer: (@Sendable () throws -> EnrollmentHTTPResponse)? = nil,
        proofFailures: Int = 0, challengeFailures: Int = 0, tokens: [Data] = [stagedToken],
        otherClaim: Bool = false, replay: Bool = false
    ) {
        self.otherClaim = otherClaim
        self.replay = replay
        self.firstClaimAnswer = firstClaimAnswer
        self.proofFailures = proofFailures
        self.challengeFailures = challengeFailures
        self.tokens = tokens
    }

    func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
        steps.append("claim")
        // The server replays the claim it already made, so the answer to a retry has status 200.
        let isReplay = steps.count > 1
        _ = try PreauthorisedEnrollmentProtocolV2.decodeClaimInitiationV3(body)
        let request = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(request["messageType"] as? String == "preauthorized-claim-initiation")
        #expect(request["protocolVersion"] as? Int == 3)
        #expect(request["deviceIdentityCustody"] as? String == "system-keychain-root-helper/v1")
        claimedTokens.append(try #require(tokens.first {
            request["preAuthorization"] as? String == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL($0)
        }))
        let authorizationUseID = "123e4567-e89b-42d3-a456-426614174004"
        let projection: [String: Any] = [
            "authorizationUseId": authorizationUseID, "claimId": claimID, "challengeId": claimID,
            "deviceId": deviceID, "keyId": keyID,
            "endpointUpdateVariant": BrewMDMAgentBuild.variant.rawValue, "proposedDeviceName": "Build Mac",
            "platform": "macos", "deviceIdentityCustody": "system-keychain-root-helper/v1",
            "publicKey": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(FixedSigningKey().publicBytes),
        ]
        var projected = Data("brewmdm.pre-authorisation-proof-projection.v1".utf8)
        projected.append(0)
        projected.append(try Self.json(projection))
        if let answer = firstClaimAnswer {
            firstClaimAnswer = nil
            return try answer()
        }
        return EnrollmentHTTPResponse(statusCode: isReplay ? 200 : 201, retryAfter: nil, body: try Self.json([
            "messageType": "preauthorized-claim-created", "protocolVersion": 2,
            "instanceId": instanceID, "claimId": claimID, "authorizationUseId": authorizationUseID,
            "claimSecret": Self.encoded(2), "expiresAt": unixTime + 300,
            "proofKind": "enrollment-key-possession", "challenge": Self.encoded(3), "challengeId": claimID,
            "deviceId": deviceID, "keyId": keyID, "method": "POST",
            "registeredRoute": "/agent/v1/enrollment/complete", "issuedAt": unixTime,
            "challengeExpiresAt": unixTime + 300, "bodyDigest": Self.digest(projected),
        ]))
    }

    func provePreapproval(
        body: Data, claimID _: String, claimSecret _: DeviceClaimSecret
    ) async throws -> EnrollmentHTTPResponse {
        steps.append("proof")
        try EnrollmentApplicationModels.validateProofSubmission(body)
        if proofFailures > 0 {
            proofFailures -= 1
            return EnrollmentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
        }
        return EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
    }

    func claimChallenge(
        body: Data, claimID _: String, claimSecret _: DeviceClaimSecret
    ) async throws -> EnrollmentHTTPResponse {
        steps.append("challenge")
        if challengeFailures > 0 {
            challengeFailures -= 1
            return EnrollmentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
        }
        _ = try DeviceEnrollmentCommitmentProtocolV2.decodePlatformPrefixProposal(body)
        let answer = try Self.json([
            "messageType": "enrollment-commitment-challenge", "protocolVersion": 2,
            "deviceIdentityCustody": "system-keychain-root-helper/v1",
            "instanceId": instanceID, "proofKind": "enrollment-commitment",
            "challenge": Self.encoded(5), "challengeId": claimID, "deviceId": deviceID, "keyId": keyID,
            "deviceAuthorityVersion": 1, "expectedPolicyKeyEpoch": 1,
            "platform": "macos", "homebrewPrefix": "/opt/homebrew",
            "method": "POST", "registeredRoute": "/agent/v1/enrollment/complete",
            "issuedAt": unixTime, "expiresAt": unixTime + 300, "bodyDigest": Self.digest(body),
        ])
        commitment = try DeviceEnrollmentCommitmentProtocolV2.decodeChallengeTransport(answer)
        return EnrollmentHTTPResponse(statusCode: 200, retryAfter: nil, body: answer)
    }

    func completeEnrollment(
        body: Data, claimID _: String, claimSecret _: DeviceClaimSecret, idempotencyKey _: String
    ) async throws -> EnrollmentHTTPResponse {
        steps.append("completion")
        let proof = try DeviceEnrollmentCommitmentProtocolV2.decodeSubmissionTransport(body)
        let signed = try #require(commitment)
        let signature = try #require(proof["signature"] as? String)
        #expect(try DeviceEnrollmentCommitmentProtocolV2.verifySignature(
            publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(FixedSigningKey().publicBytes),
            signature: signature, envelope: signed))
        if replay, steps.filter({ $0 == "completion" }).count == 1 {
            throw EnrollmentHTTPTransportError.transportFailedPostDispatch
        }
        let receipt: [String: Any] = [
            "protocolVersion": 2, "deviceIdentityCustody": "system-keychain-root-helper/v1",
            "platform": "macos", "homebrewPrefix": "/opt/homebrew",
            "instanceId": instanceID, "claimId": otherClaim ? keyID : claimID, "deviceId": deviceID, "keyId": keyID,
            "sessionId": "123e4567-e89b-42d3-a456-426614174006",
            "deviceName": "Build Mac", "placement": "engineering/macos",
            "deviceAuthorityVersion": 1, "expectedPolicyKeyEpoch": 1,
            "enrolledAt": unixTime, "sessionIdleExpiresAt": unixTime + 300,
            "sessionAbsoluteExpiresAt": unixTime + 900,
        ]
        if replay {
            return EnrollmentHTTPResponse(statusCode: 200, retryAfter: nil, body: try Self.json([
                "credentialState": "not-reissued", "receipt": receipt,
            ]))
        }
        let session: [String: Any] = [
            "messageType": "device-session", "protocolVersion": 2, "authorizationScheme": "Bearer",
            "sessionToken": Self.encoded(8), "issuedAt": unixTime,
            "idleExpiresAt": unixTime + 300, "expiresAt": unixTime + 900,
        ]
        return EnrollmentHTTPResponse(statusCode: 200, retryAfter: nil, body: try Self.json([
            "credentialState": "issued", "receipt": receipt, "session": session,
        ]))
    }

    private static func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func encoded(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }

    private static func digest(_ data: Data) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
    }
}

private struct CurrentPlatformValidator: EnrollmentPlatformPrefixValidationProviding {
    func beginValidation() throws -> EnrollmentPlatformPrefixValidation {
        let binding = try EnrollmentPlatformPrefixBinding.currentMacOSAuthority()
        return EnrollmentPlatformPrefixValidation(
            binding: binding, canonicalProposal: try binding.canonicalProposalData(), recheck: {}
        )
    }
}

private final class FixedSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    // A fixed synthetic key, so a restarted custodian signs as the same device.
    private let key: P256.Signing.PrivateKey

    init() {
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32)) else {
            preconditionFailure("invalid synthetic test key")
        }
        self.key = key
    }

    var publicBytes: Data { key.publicKey.x963Representation }
    func publicKeyX963() async throws -> Data { publicBytes }
    func sign(_ data: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        let helper = try #require(BrewMDMRootHelperDeviceIdentitySigningPurpose(rawValue: purpose.rawValue))
        try #require(helper.admits(data, publicKey: publicBytes))
        if (try? DeviceEnrollmentCommitmentProtocolV2.parseSignedBytes(data)) != nil {
            #expect(purpose == .deviceEnrollmentCommitmentV2)
        }
        if (try? DeviceEnrollmentBindingProtocolV5.parseSignedBytes(data)) != nil {
            #expect(purpose == .deviceEnrollmentBindingV5)
        }
        return try key.signature(for: data).rawRepresentation
    }
}

private struct FixedKeyProvider: DeviceIdentityKeyProvider {
    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey { FixedSigningKey() }
}

private struct DiscardedStatus: BrewMDMDaemonStatusUpdating {
    func update(_: BrewMDMDaemonStatusSnapshot) {}
}

private final class RecordedStatus: BrewMDMDaemonStatusUpdating {
    private let snapshots = Mutex<[BrewMDMDaemonStatusSnapshot]>([])
    var states: [BrewMDMDaemonStatusState] { snapshots.withLock { $0.map(\.state) } }
    func update(_ snapshot: BrewMDMDaemonStatusSnapshot) { snapshots.withLock { $0.append(snapshot) } }
}

private struct FixedSessionMinter: BrewMDMDeviceSessionMinting {
    func mint(
        binding _: BrewMDMEnrollmentBinding, signingKey _: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        try DeviceSessionCredential(bytes: Data(repeating: 0x55, count: 32))
    }
}
