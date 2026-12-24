import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMXPC
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport
@testable import BrewMDMReportingTransport

private struct InteractiveClaimResponseFixture: BrewMDMEnrollmentStarting, EnrollmentHTTPTransport {
    let statusCode: Int

    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        try await InteractiveDeviceEnrollmentClient(
            origin: configuration.origin,
            approvalOrigin: configuration.approvalOrigin,
            signingKey: signingKey,
            transport: self,
            platformPrefixValidator: ProductionMacOSEnrollmentPlatformPrefixValidator(),
            unixSeconds: { 1_785_751_200 },
            idempotencyKey: { "enrollment-operation-0001" }
        ).begin(proposedDeviceName: configuration.proposedDeviceName, proposedPlacement: nil)
    }

    func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
        let claim = try DeviceAuthenticationProtocolV2.decodeEnrollmentTransport(body)
        #expect(claim["messageType"] as? String == "interactive-claim-initiation")
        return EnrollmentHTTPResponse(statusCode: statusCode, retryAfter: nil, body: Data())
    }

    func provePreapproval(body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws
        -> EnrollmentHTTPResponse
    {
        try unexpectedClaimAction()
    }

    func claimChallenge(body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws
        -> EnrollmentHTTPResponse
    {
        try unexpectedClaimAction()
    }

    func completeEnrollment(
        body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret, idempotencyKey _: String
    ) async throws -> EnrollmentHTTPResponse {
        try unexpectedClaimAction()
    }

    private func unexpectedClaimAction() throws -> EnrollmentHTTPResponse {
        Issue.record("A refused initiation must not dispatch a follow-up request")
        throw EnrollmentHTTPTransportError.invalidRequest
    }
}

/// Halves each backoff ceiling so tests see a deterministic, visibly jittered wait.
private let halfCeilingJitter: @Sendable (UInt64) -> UInt64 = { $0 / 2 }

@Suite("daemon enrollment custody")
struct BrewMDMEnrollmentCustodianTests {
    @Test("managed file is removed once the token is settled and failures use a new interactive claim",
          arguments: ["success", "initiation", "proof", "completion"])
    func managedFileEnrollment(_ outcome: String) async throws {
        let issued = try issuedResult()
        let managed = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            preapprovalResults: outcome == "proof" ? [.failure(EnrollmentTransportError.terminal)] : [.success(())],
            completionResults: outcome == "completion" ? [.failure(EnrollmentTransportError.terminal)] : [
                .success(EnrollmentResult(
                    receipt: issued.receipt, platformPrefix: issued.platformPrefix,
                    credentialState: issued.credentialState, sessionCredential: issued.sessionCredential,
                    approvalProvenance: .organisationalAuthorisation
                )),
            ]
        )
        let interactive = try PendingEnrollmentFixture(locatorCode: "12HJKMNP", completionResults: [.success(issued)])
        let starter = ManagedStarterFixture(managed: outcome == "initiation" ? nil : managed, interactive: interactive)
        let bindings = BindingStoreFixture()
        let statuses = StatusUpdaterFixture()
        let config = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac",
            proposedPlacement: "engineering/macos", enrollmentTokenSource: .file
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(config), keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: bindings, sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: statuses, sleep: { _ in throw UnexpectedRetryError() }
        )
        try await custodian.establishSession()
        let success = outcome == "success"
        // A refused proof ends that claim only: the token stays until the Mac is enrolled.
        let events = switch outcome {
        case "success": ["managed", "remove"]
        case "proof": ["managed", "interactive", "remove"]
        default: ["managed", "remove", "interactive"]
        }
        #expect(starter.events.withLock { $0 } == events)
        #expect(managed.preapprovalCount == (outcome == "initiation" ? 0 : 1))
        #expect(interactive.preapprovalCount == (success ? 0 : 1))
        #expect(statuses.snapshots.compactMap(\.locatorCode) == (success ? [] : ["12HJKMNP"]))
        #expect(bindings.binding?.approvalProvenance == (success ? .organisationalAuthorisation : .interactive))
    }

    @Test("a token enrolment retries each lost step and removes the file once the proof is accepted")
    func tokenEnrolmentSurvivesLostResponses() async throws {
        let managed = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            preapprovalResults: [
                .failure(EnrollmentTransportError.retryable(.preapproval)),
                .failure(EnrollmentTransportError.preapprovalOutcomeUnknown),
            ],
            completionResults: [
                .failure(EnrollmentTransportError.retryable(.completion)), .success(try issuedResult()),
            ]
        )
        let interactive = try PendingEnrollmentFixture(locatorCode: "12HJKMNP", completionResults: [.success(try issuedResult())])
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive, claimFailure: { events in
            events.count < 3 ? .retryable(.preapproval) : nil
        })
        let sleeps = Mutex<[UInt64]>([])
        let custodian = try tokenCustodian(starter, sleep: { delay in sleeps.withLock { $0.append(delay) } })

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0 } == ["managed", "managed", "managed", "remove"])
        #expect(managed.preapprovalCount == 2)
        #expect(managed.completionCount == 2)
        // Two claim waits that grow, then one for the proof and one for the completion.
        #expect(sleeps.withLock { $0 } == [2, 5, 2, 2])
        #expect(await custodian.hasActiveSession())
    }

    @Test("when the retries run out the token is kept, and a replaced claim offers it again")
    func exhaustedTokenIsKeptAndOfferedAgain() async throws {
        let managed = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP", completionResults: [.success(try issuedResult())]
        )
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP", completionResults: [
                .failure(EnrollmentTransportError.terminal), .success(try issuedResult()),
            ]
        )
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive, claimFailure: { events in
            events.contains("interactive") ? nil : .retryable(.preapproval)
        })
        let logger = EndpointLogRecorder()
        let custodian = try tokenCustodian(starter, logger: logger, sleep: { _ in })

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0 } == [
            "managed", "managed", "managed", "managed", "managed", "interactive", "managed", "remove",
        ])
        #expect(await custodian.hasActiveSession())
        let token = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let encoded = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(token)
        #expect(!logger.records.isEmpty)
        #expect(!logger.records.contains { $0.message.contains(encoded) })
    }

    @Test("an outage after the claim is held does not lose the token", arguments: ["proof", "lapsed claim", "completion"])
    func outageAfterTheClaimResumesIt(_ step: String) async throws {
        let outage = [Result<Void, Error>](repeating: .failure(EnrollmentTransportError.retryable(.preapproval)), count: 5)
        let lostCompletions = [Result<EnrollmentResult, Error>](
            repeating: .failure(EnrollmentTransportError.retryable(.completion)), count: 5
        )
        let proofs: [Result<Void, Error>] = switch step {
        case "proof": outage + [.success(())]
        // The outage outlived the claim, so the server refuses its proof.
        case "lapsed claim": outage + [.failure(EnrollmentTransportError.terminal), .success(())]
        default: [.success(())]
        }
        let managed = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP", preapprovalResults: proofs,
            completionResults: (step == "completion" ? lostCompletions : []) + [.success(try issuedResult())]
        )
        // The server is back, but nobody approves this claim before it ends.
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP", completionResults: [
                .failure(EnrollmentTransportError.terminal), .success(try issuedResult()),
            ]
        )
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive)
        let custodian = try tokenCustodian(starter, sleep: { _ in })

        try await custodian.establishSession()

        let events = switch step {
        case "proof": ["managed", "interactive", "remove"]
        case "lapsed claim": ["managed", "interactive", "managed", "remove"]
        default: ["managed", "remove", "interactive"]
        }
        #expect(starter.events.withLock { $0 } == events)
        #expect(interactive.completionCount == 1)
        #expect(await custodian.hasActiveSession())
    }

    // The server repeats a pending claim under a new name, for the same token and device key.
    @Test("a Mac renamed during an outage claims under its new name", arguments: ["claim", "proof"])
    func renamedMacClaimsUnderItsNewName(_ step: String) async throws {
        let lost = [Result<Void, Error>](repeating: .failure(EnrollmentTransportError.retryable(.preapproval)), count: 5)
        let managed = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP", preapprovalResults: (step == "proof" ? lost : []) + [.success(())],
            completionResults: [.success(try issuedResult())]
        )
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP", completionResults: [
                .failure(EnrollmentTransportError.terminal), .success(try issuedResult()),
            ]
        )
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive, claimFailure: { events in
            step == "proof" || events.contains("interactive") ? nil : .retryable(.preapproval)
        })
        let custodian = try renamedMac(starter)

        try await custodian.establishSession()

        // A claim that the server answered is resumed as it is, so it is not made again.
        let lostClaims = [String](repeating: "Build Mac", count: 5) + ["Renamed Mac"]
        #expect(starter.claimedNames.withLock { $0 } == (step == "claim" ? lostClaims : ["Build Mac"]))
        #expect(starter.events.withLock { $0 }.suffix(2) == (step == "proof" ? ["interactive", "remove"] : ["managed", "remove"]))
        #expect(interactive.completionCount == 1)
        #expect(await custodian.hasActiveSession())
    }

    /// A Mac whose name changes after its first claim.
    private func renamedMac(_ starter: ManagedStarterFixture) throws -> BrewMDMEnrollmentCustodian {
        let origin = try configuration().origin
        let named = { (name: String) in
            BrewMDMEnrollmentConfiguration(
                origin: origin, proposedDeviceName: name, proposedPlacement: nil, enrollmentTokenSource: .file
            )
        }
        return BrewMDMEnrollmentCustodian(
            configurationReader: SequencedConfigurationReaderFixture([
                .success(named("Build Mac")), .success(named("Renamed Mac")),
            ]),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(), sleep: { _ in }
        )
    }

    @Test("an interactive enrolment removes a token that was never settled")
    func interactiveEnrolmentRemovesAnUnsettledToken() async throws {
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP", completionResults: [.success(try issuedResult())]
        )
        let starter = ManagedStarterFixture(managed: nil, interactive: interactive, claimFailure: { _ in
            .retryable(.preapproval)
        })
        let custodian = try tokenCustodian(starter, sleep: { _ in })

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0 }.suffix(2) == ["interactive", "remove"])
        #expect(await custodian.hasActiveSession())
    }

    @Test("a fault on the Mac falls back at once and keeps the token until the Mac is enrolled")
    func localFaultKeepsTheToken() async throws {
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP", completionResults: [.success(try issuedResult())]
        )
        let starter = ManagedStarterFixture(managed: nil, interactive: interactive, claimFailure: { _ in .terminal })
        let custodian = try tokenCustodian(starter, sleep: { _ in throw UnexpectedRetryError() })

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0 } == ["managed", "interactive", "remove"])
    }

    @Test("stopping during a claim retry keeps the staged token")
    func cancelledRetryKeepsTheToken() async throws {
        let interactive = try PendingEnrollmentFixture(locatorCode: "12HJKMNP", completionResults: [])
        let starter = ManagedStarterFixture(managed: nil, interactive: interactive, claimFailure: { _ in
            .retryable(.preapproval)
        })
        let custodian = try tokenCustodian(starter, sleep: { _ in throw CancellationError() })

        await #expect(throws: CancellationError.self) { try await custodian.establishSession() }

        #expect(starter.events.withLock { $0 } == ["managed"])
    }

    private func tokenCustodian(
        _ starter: ManagedStarterFixture,
        logger: EndpointLogRecorder = EndpointLogRecorder(),
        sleep: @escaping @Sendable (UInt64) async throws -> Void
    ) throws -> BrewMDMEnrollmentCustodian {
        let config = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac",
            proposedPlacement: "engineering/macos", enrollmentTokenSource: .file
        )
        return BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(config), keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: BindingStoreFixture(), sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(), logger: logger, sleep: sleep, jitter: halfCeilingJitter
        )
    }

    // Reads this host's managed preferences as production does, so it holds
    // wherever no enrolment profile is installed.
    @Test("a profile token source without a forced token starts one interactive claim")
    func profileSourceWithoutTokenUsesInteractiveClaim() async throws {
        let issued = try issuedResult()
        let interactive = try PendingEnrollmentFixture(locatorCode: "12HJKMNP", completionResults: [.success(issued)])
        let starter = ManagedStarterFixture(managed: nil, interactive: interactive)
        let bindings = BindingStoreFixture()
        let statuses = StatusUpdaterFixture()
        let config = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac",
            proposedPlacement: "engineering/macos", enrollmentTokenSource: .profile
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(config), keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: bindings, sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: statuses, sleep: { _ in throw UnexpectedRetryError() }
        )
        try await custodian.establishSession()
        #expect(starter.events.withLock { $0 } == ["interactive"])
        #expect(interactive.preapprovalCount == 1)
        #expect(statuses.snapshots.compactMap(\.locatorCode) == ["12HJKMNP"])
        #expect(bindings.binding?.approvalProvenance == .interactive)
    }

    @Test("retains one claim across approval polling then persists only the success binding")
    func enrollsWithoutRotatingDuringApprovalPolling() async throws {
        let signingKey = SigningKeyFixture()
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [
                .failure(EnrollmentTransportError.retryable(.completion)),
                .success(try issuedResult()),
            ]
        )
        let starter = EnrollmentStarterFixture([pending])
        let bindings = BindingStoreFixture()
        let statuses = StatusUpdaterFixture()
        let logger = EndpointLogRecorder()
        let sleeps = Mutex<[UInt64]>([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: bindings,
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: statuses,
            logger: logger,
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } },
            jitter: halfCeilingJitter
        )

        try await custodian.establishSession()

        #expect(starter.beginCount == 1)
        #expect(pending.preapprovalCount == 1)
        #expect(pending.completionCount == 2)
        // First error wait: ceiling 5 s halved by the injected jitter.
        #expect(sleeps.withLock { $0 } == [2])
        let binding = try #require(bindings.binding)
        #expect(binding.origin == "https://brewmdm.uk")
        #expect(binding.instanceID == instanceID)
        #expect(binding.deviceID == deviceID)
        #expect(binding.keyID == keyID)
        #expect(binding.platform == "macos")
        #expect(binding.homebrewPrefix == "/opt/homebrew")
        #expect(
            binding.keyFingerprint
                == Data(SHA256.hash(data: try await signingKey.publicKeyX963()))
        )
        #expect(await custodian.hasActiveSession())
        #expect(statuses.snapshots.last?.state == .enrolled)
        #expect(statuses.snapshots.first?.locatorCode == "01HJKMNP")
        #expect(statuses.snapshots.first?.locatorRotated == false)
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .enrollmentRefused,
            cause: .enrollmentRetryableCompletion
        )))
    }

    @Test("an active-name enrollment block logs its remedy and exponentially backs off")
    func backsOffActiveNameEnrollmentBlock() async throws {
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [
                .failure(EnrollmentTransportError.blocked(.activeNameConflict)),
                .failure(EnrollmentTransportError.blocked(.activeNameConflict)),
                .failure(EnrollmentTransportError.blocked(.activeNameConflict)),
                .failure(EnrollmentTransportError.blocked(.activeNameConflict)),
                .failure(EnrollmentTransportError.blocked(.activeNameConflict)),
                .failure(EnrollmentTransportError.blocked(.activeNameConflict)),
                .failure(EnrollmentTransportError.blocked(.activeNameConflict)),
                .success(try issuedResult()),
            ]
        )
        let starter = EnrollmentStarterFixture([pending])
        let logger = EndpointLogRecorder()
        let sleeps = Mutex<[UInt64]>([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } },
            jitter: { _ in 0 }
        )

        try await custodian.establishSession()

        #expect(starter.beginCount == 1)
        #expect(pending.completionCount == 8)
        #expect(sleeps.withLock { $0 } == [30, 60, 120, 240, 480, 600, 600])
        #expect(logger.records.filter {
            $0.cause == .enrollmentActiveNameConflict
        }.count == 7)
        #expect(logger.records.contains {
            $0.message
                == "event=enrollment-refused cause=enrollment-name-conflict-retire-existing-endpoint"
        })
    }

    @Test("authenticated enrollment preserves legacy v2 and establishes v4 authority")
    func reenrollsLegacyV2IntoV4() async throws {
        let legacyFixture = try LegacyV2EnrollmentDirectoryFixture()
        let legacyBytes = try #require(Data(base64Encoded: legacyV2BindingBase64))
        try legacyBytes.write(to: legacyFixture.legacyURL)
        #expect(chmod(legacyFixture.legacyURL.path, S_IRUSR | S_IWUSR) == 0)
        let signingKey = SigningKeyFixture()
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.success(try issuedResult())]
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([pending]),
            bindingStore: legacyFixture.store,
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        try await custodian.establishSession()

        let persisted = try legacyFixture.store.read(
            verifyingWith: try await signingKey.publicKeyX963()
        )
        #expect(persisted.platform == "macos")
        #expect(persisted.homebrewPrefix == "/opt/homebrew")
        #expect(try Data(contentsOf: legacyFixture.legacyURL) == legacyBytes)
        #expect(FileManager.default.fileExists(atPath: legacyFixture.v4URL.path))
        #expect(await custodian.hasActiveSession())
    }

    @Test("authenticated enrollment preserves legacy v3 and establishes v4 authority")
    func reenrollsLegacyV3IntoV4() async throws {
        let legacyFixture = try LegacyV2EnrollmentDirectoryFixture()
        let legacyBytes = try #require(Data(base64Encoded: legacyV3BindingBase64))
        try legacyBytes.write(to: legacyFixture.legacyV3URL)
        #expect(chmod(legacyFixture.legacyV3URL.path, S_IRUSR | S_IWUSR) == 0)
        let signingKey = SigningKeyFixture()
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.success(try issuedResult())]
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([pending]),
            bindingStore: legacyFixture.store,
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        try await custodian.establishSession()

        #expect(try Data(contentsOf: legacyFixture.legacyV3URL) == legacyBytes)
        #expect(FileManager.default.fileExists(atPath: legacyFixture.v4URL.path))
        #expect(await custodian.hasActiveSession())
    }

    @Test(
        "claim-creation transport failures retain their bounded causes",
        arguments: [
            (EnrollmentTransportError.invalidInput, BrewMDMEndpointLogCause.enrollmentInvalidInput),
            (EnrollmentTransportError.terminal, BrewMDMEndpointLogCause.enrollmentTerminal),
            (EnrollmentTransportError.cancelled, BrewMDMEndpointLogCause.cancelled),
            (
                EnrollmentTransportError.retryable(.preapproval),
                BrewMDMEndpointLogCause.enrollmentRetryablePreapproval
            ),
            (
                EnrollmentTransportError.retryable(.completion),
                BrewMDMEndpointLogCause.enrollmentRetryableCompletion
            ),
            (
                EnrollmentTransportError.blocked(.activeNameConflict),
                BrewMDMEndpointLogCause.enrollmentActiveNameConflict
            ),
            (
                EnrollmentTransportError.preapprovalOutcomeUnknown,
                BrewMDMEndpointLogCause.enrollmentPreapprovalOutcomeUnknown
            ),
            (
                EnrollmentTransportError.concurrentAction,
                BrewMDMEndpointLogCause.enrollmentConcurrentAction
            ),
        ]
    )
    func logsBoundedClaimCreationFailure(
        _ transportError: EnrollmentTransportError,
        _ expectedCause: BrewMDMEndpointLogCause
    ) async throws {
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: FailingEnrollmentStarterFixture(transportError),
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { _ in throw CancellationError() }
        )

        await #expect(throws: CancellationError.self) {
            try await custodian.establishSession()
        }

        #expect(logger.records == [
            BrewMDMEndpointLogRecord(component: .daemon, event: .enrollmentAttempt),
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .enrollmentRefused,
                cause: expectedCause
            ),
        ])
    }

    struct ClaimDiagnosticCase: Sendable {
        let apiOrigin: String
        let approvalOrigin: String?
        let status: Int
        let cause: String
    }

    @Test(
        "only interactive initiation not found on an explicitly split origin gets the split-origin diagnostic",
        arguments: [
            ClaimDiagnosticCase(
                apiOrigin: "https://device.example", approvalOrigin: "https://approve.example",
                status: 404, cause: "enrollment-split-origin-claim-not-found"
            ),
            ClaimDiagnosticCase(
                apiOrigin: "https://device.example:8443", approvalOrigin: "https://device.example",
                status: 404, cause: "enrollment-split-origin-claim-not-found"
            ),
            ClaimDiagnosticCase(
                apiOrigin: "https://device.example", approvalOrigin: nil,
                status: 404, cause: "enrollment-terminal"
            ),
            ClaimDiagnosticCase(
                apiOrigin: "https://DEVICE.example:443", approvalOrigin: "https://device.example",
                status: 404, cause: "enrollment-terminal"
            ),
            ClaimDiagnosticCase(
                apiOrigin: "https://device.example", approvalOrigin: "https://approve.example",
                status: 403, cause: "enrollment-terminal"
            ),
            ClaimDiagnosticCase(
                apiOrigin: "https://device.example", approvalOrigin: "https://approve.example",
                status: 201, cause: "enrollment-terminal"
            ),
            ClaimDiagnosticCase(
                apiOrigin: "https://device.example", approvalOrigin: "https://approve.example",
                status: 503, cause: "enrollment-retryable-preapproval"
            ),
        ]
    )
    func splitOriginClaimDiagnostics(_ example: ClaimDiagnosticCase) async throws {
        let apiOrigin = example.apiOrigin
        let approvalOrigin = example.approvalOrigin
        let statusCode = example.status
        let expectedCause = example.cause
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(
                try configuration(approvalOrigin: approvalOrigin, origin: apiOrigin)
            ),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: InteractiveClaimResponseFixture(statusCode: statusCode),
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { _ in throw CancellationError() }
        )

        await #expect(throws: CancellationError.self) {
            try await custodian.establishSession()
        }

        #expect(
            logger.records.map(\.message) == [
                "event=enrollment-attempt",
                "event=enrollment-refused cause=\(expectedCause)",
            ])
    }

    @Test("preapproval retry and outcome-unknown retain their bounded causes")
    func logsBoundedPreapprovalCauses() async throws {
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            preapprovalResults: [
                .failure(EnrollmentTransportError.retryable(.preapproval)),
                .failure(EnrollmentTransportError.preapprovalOutcomeUnknown),
            ],
            completionResults: [.success(try issuedResult())]
        )
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: EnrollmentStarterFixture([pending]),
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { _ in }
        )

        try await custodian.establishSession()

        #expect(pending.preapprovalCount == 2)
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .enrollmentRefused,
            cause: .enrollmentRetryablePreapproval
        )))
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .enrollmentRefused,
            cause: .enrollmentPreapprovalOutcomeUnknown
        )))
    }

    @Test("a recreated claim explicitly marks the previous locator invalid")
    func marksRecreatedLocatorAsRotated() async throws {
        let first = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.failure(EnrollmentTransportError.terminal)]
        )
        let second = try PendingEnrollmentFixture(
            locatorCode: "02HJKMNP",
            completionResults: [.success(try issuedResult())]
        )
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: EnrollmentStarterFixture([first, second]),
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: statuses,
            sleep: { _ in }
        )

        try await custodian.establishSession()

        let pending = statuses.snapshots.filter { $0.state == .awaitingApproval }
        #expect(pending.map(\.locatorCode) == ["01HJKMNP", "02HJKMNP"])
        #expect(pending.map(\.locatorRotated) == [false, true])
    }

    @Test("the companion drops an abandoned code before waiting for a new claim", arguments: [true, false])
    func clearsAbandonedLocatorBeforeRetry(duringProof: Bool) async throws {
        let first = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            preapprovalResults: duringProof ? [.failure(EnrollmentTransportError.terminal)] : [.success(())],
            completionResults: [.failure(EnrollmentTransportError.terminal)]
        )
        let second = try PendingEnrollmentFixture(
            locatorCode: "02HJKMNP",
            completionResults: [.failure(EnrollmentTransportError.retryable(.completion)), .success(try issuedResult())]
        )
        let store = BrewMDMDaemonStatusStore(operationProjection: { nil }, upgradeDeferralProjection: { [] })
        let waits = Mutex<[BrewMDMDaemonStatusSnapshot]>([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: EnrollmentStarterFixture([first, second]),
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: store,
            sleep: { _ in waits.withLock { $0.append(store.daemonStatus()) } }
        )

        try await custodian.establishSession()

        let snapshots = waits.withLock { $0 }
        #expect(snapshots.map(\.state) == [.starting, .awaitingApproval])
        #expect(snapshots.first?.locatorCode == nil)
        #expect(snapshots.first?.verificationURI == nil)
        #expect(snapshots.last?.locatorCode == "02HJKMNP")
        #expect(snapshots.last?.locatorRotated == true)
        #expect(store.daemonStatus().state == .enrolled)
    }

    @Test("restart with no binding creates a fresh memory-only claim")
    func restartAbandonsPendingClaim() async throws {
        let firstStatus = StatusUpdaterFixture()
        let firstCapability = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.failure(CancellationError())]
        )
        let first = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: EnrollmentStarterFixture([firstCapability]),
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: firstStatus,
            sleep: { _ in }
        )
        await #expect(throws: CancellationError.self) {
            try await first.establishSession()
        }

        let secondStatus = StatusUpdaterFixture()
        let secondCapability = try PendingEnrollmentFixture(
            locatorCode: "02HJKMNP",
            completionResults: [.failure(CancellationError())]
        )
        let second = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: EnrollmentStarterFixture([secondCapability]),
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: secondStatus,
            sleep: { _ in }
        )
        await #expect(throws: CancellationError.self) {
            try await second.establishSession()
        }

        #expect(firstStatus.snapshots.last?.locatorCode == "01HJKMNP")
        #expect(secondStatus.snapshots.last?.locatorCode == "02HJKMNP")
    }

    @Test("an existing exact binding remints a session without creating a claim")
    func remintsSessionAfterRestart() async throws {
        let signingKey = SigningKeyFixture()
        let stored = try await binding(signingKey: signingKey)
        let bindings = BindingStoreFixture(stored)
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: bindings,
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        try await custodian.establishSession()

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 1)
        #expect(await custodian.hasActiveSession())
    }

    @Test("Script preparation failure keeps policy work closed but still exchanges independent work",
          arguments: [true, false])
    func scriptPreparationFailure(online: Bool) async throws {
        let fixture = try await ScriptBootstrapFixture(origin: "https://script-cycle.example.invalid")
        let port = try await fixture.makeTransport()
        let ack = try await fixture.custodian.reconcileScriptReplayBootstrap(using: port)
        let ledger = try fixture.ledger(expected: ack.publicationID)
        let policy = try await ScriptConvergenceFixture(directory: fixture.directory.directory.path, binding: fixture.enrolled)
        var scripts = policy.cycle(
            custodian: fixture.custodian, disk: fixture.directory.store, keys: KeyProviderFixture(fixture.signingKey)
        )
        let events = Mutex<[String]>([])
        scripts.makeTransport = { _ in
            events.withLock { $0.append("prepare") }
            throw URLError(.notConnectedToInternet)
        }
        let convergence = HomebrewRemotePolicyConvergenceRefresher(
            refreshOnline: { credential in
                events.withLock { $0.append(credential == nil ? "ordinary" : "script") }
                guard online else { throw URLError(.cannotConnectToHost) }
                return (.idempotent, policy.response)
            },
            policyProvider: policy, scripts: scripts, upgradeSafetyDrainer: NoUpgradeSafetyDrainer(),
            logger: BrewMDMDiscardingEndpointLogger(),
            scriptWork: {
                events.withLock { $0.append("exchange") }
                return true
            }
        )
        await convergence.refresh()
        #expect(events.withLock { $0 } == ["prepare", "ordinary", "exchange"])
        #expect(try ledger.records().isEmpty)
        #expect(try ledger.pendingResult() == nil)
    }

    @Test("production convergence admits a signed assignment and retries only the recorded non-root refusal")
    func daemonManagedScriptConvergence() async throws {
        let fixture = try await ScriptBootstrapFixture(origin: "https://script-convergence.example.invalid")
        let custodian = fixture.custodian
        let port = try await fixture.makeTransport()
        let ack = try await custodian.reconcileScriptReplayBootstrap(using: port)
        let ledger = try fixture.ledger(expected: ack.publicationID)
        let directory = fixture.directory.directory
        // The actual runner must refuse even when CI happens to run as the service user.
        try Data().write(to: directory.appending(path: "managed-script-workspaces"))
        let policy = try await ScriptConvergenceFixture(directory: directory.path, binding: fixture.enrolled)
        ScriptConvergenceHTTP.exchange.withLock { $0 = .init(policy: policy.response, publication: ack.publicationID) }
        defer { ScriptConvergenceHTTP.exchange.withLock { $0 = nil } }
        let transport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: fixture.enrolled.origin)), protocolClasses: [ScriptConvergenceHTTP.self]
        )
        var scripts = policy.cycle(custodian: custodian, disk: fixture.directory.store, keys: KeyProviderFixture(fixture.signingKey))
        scripts.makeTransport = { _ in transport }
        let client = PolicyRefreshClient(sessionAcquirer: custodian, transport: transport, store: policy.store)
        let authority = try fixture.enrolled.policyBootstrapAuthority()
        let convergence = HomebrewRemotePolicyConvergenceRefresher(
            refreshOnline: { try await client.refreshOnline(authority: authority, scriptSession: $0) },
            policyProvider: policy, scripts: scripts, upgradeSafetyDrainer: NoUpgradeSafetyDrainer(),
            logger: BrewMDMDiscardingEndpointLogger()
        )
        // Once the server may give scripts to the root runner, the policy's own must not run too.
        var held = convergence
        held.scriptWork = { false }
        await held.refresh()
        #expect(try ledger.records().isEmpty)
        #expect(try ledger.pendingResult() == nil)
        ScriptConvergenceHTTP.exchange.withLock { $0 = .init(policy: policy.response, publication: ack.publicationID) }

        await convergence.refresh()
        let pending = try #require(try ledger.pendingResult())
        let record = try decodeManagedScriptResultV1(pending)
        #expect(record.effectiveRevision == 14)
        #expect(record.purpose == "admin")
        #expect(record.outcome.kind == "refused")
        #expect(record.outcome.reason == "containment-unavailable")
        await convergence.refresh()
        let exchange = try #require(ScriptConvergenceHTTP.exchange.withLock { $0 })
        #expect(exchange.results == [pending, pending])
        let results = "/agent/v1/scripts/results"
        let effective = "/agent/v1/policy/effective"
        #expect(exchange.paths == [results, effective, results, results, results, effective])
        #expect(try ledger.pendingResult() == nil)
        #expect(try ledger.records()["admin:" + record.scriptId]?.revision == 7)
        let unrelated = try credential(0x77)
        let mismatch = try await client.refreshOnline(authority: authority, scriptSession: unrelated)
        #expect(mismatch.acceptance == .idempotent)
        #expect(mismatch.original == nil)
    }

    @Test("a session invalidated after reservation cannot cross final script admission")
    func daemonManagedScriptInvalidation() async throws {
        let fixture = try await ScriptBootstrapFixture(origin: "https://script-results.example.invalid")
        let custodian = fixture.custodian
        let session = try await custodian.acquireSession()
        let port = try await fixture.makeTransport()
        let ack = try await custodian.reconcileScriptReplayBootstrap(using: port)
        let ledger = try fixture.ledger(expected: ack.publicationID)
        let policy = try await ScriptConvergenceFixture(directory: fixture.directory.directory.path, binding: fixture.enrolled) {
            if try !ledger.records().isEmpty { await custodian.invalidateSession(rejectedCredential: session) }
        }
        let manager = PolicyTrustManager(store: policy.store)
        _ = try await manager.accept(TolerantEffectivePolicyEnvelope.decode(policy.response))
        let cycle = policy.cycle(custodian: custodian, disk: fixture.directory.store, keys: KeyProviderFixture(fixture.signingKey))
        let transport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: fixture.enrolled.origin)), protocolClasses: [ResultRetryURLFixture.self]
        )
        // A regular file cannot serve as a workspace, even on an incorrectly configured host.
        try Data().write(to: fixture.directory.directory.appending(path: "managed-script-workspaces"))
        let ready = try await ScriptPolicyConvergence.Ready(
            directory: fixture.directory.directory.path, publicationID: ack.publicationID, binding: fixture.enrolled,
            publicKey: fixture.signingKey.publicKeyX963(), transport: transport, credential: session, custodian: custodian
        )
        await #expect(throws: DeviceSessionAcquisitionError.retryable(retryAfter: nil)) {
            try await cycle.run(original: policy.response, ready: ready)
        }
        #expect(await custodian.hasActiveSession() == false)
        #expect(try ledger.records()["admin:10000000-0000-4000-8000-000000000001"]?.revision == 7)
        #expect(try ledger.pendingResult() == nil, "invalidated session reached the script runner")
    }

    @Test("daemon drains the same result after a lost receipt only under the current session")
    func daemonManagedScriptResultRetry() async throws {
        let fixture = try await ScriptBootstrapFixture(origin: "https://script-results.example.invalid")
        let custodian = fixture.custodian
        let port = try await fixture.makeTransport()
        let ack = try await custodian.reconcileScriptReplayBootstrap(using: port)
        let ledger = try fixture.ledger(expected: ack.publicationID)
        let script = "10000000-0000-4000-8000-000000000001"
        let replay = "admin:" + script
        try ledger.recordStart(of: replay, .init(revision: 7, startedAt: 1800000001, once: true), current: [replay])
        let body = Data("""
            {"schemaId":"urn:brewmdm:protocol:managed-script-result:v1","instanceId":"\(fixture.enrolled.instanceID)",
             "deviceId":"\(fixture.enrolled.deviceID)","effectiveRevision":20,"scriptId":"\(script)","scriptRevision":7,
             "runId":"40000000-0000-4000-8000-000000000001","purpose":"admin","startedAt":1800000001,
             "durationMilliseconds":25,"outcome":{"kind":"exited","exitCode":0},
             "stdout":{"maskedText":"fixture","truncated":false},"stderr":{"maskedText":"","truncated":false}}
            """.utf8)
        try ledger.replacePendingResult(expected: nil, with: body)
        ResultRetryURLFixture.requests.withLock { $0 = [] }
        let transport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: fixture.enrolled.origin)), protocolClasses: [ResultRetryURLFixture.self]
        )
        let ready = try await ScriptPolicyConvergence.Ready(
            directory: fixture.directory.directory.path, publicationID: ack.publicationID,
            binding: fixture.enrolled, publicKey: fixture.signingKey.publicKeyX963(), transport: transport,
            credential: custodian.acquireSession(), custodian: custodian
        )
        let gate = DarwinHomebrewContainmentInvocationGate(
            testDirectory: fixture.directory.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        let foreign = try #require(String(bytes: body, encoding: .utf8)).replacingOccurrences(
            of: fixture.enrolled.deviceID, with: "50000000-0000-4000-8000-000000000002"
        )
        await #expect(throws: ManagedScriptPolicyError.invalidEntry) { try await ready.send(Data(foreign.utf8)) }
        #expect(ResultRetryURLFixture.requests.withLock { $0.isEmpty })
        await #expect(throws: AgentHTTPTransportError.transportFailed) { try await ready.retryPending(gate: gate) }
        #expect(try ledger.pendingResult() == body)
        try await ready.retryPending(gate: gate)
        #expect(try ledger.pendingResult() == nil)
        #expect(ResultRetryURLFixture.requests.withLock { $0 } == [body, body])
        await custodian.releaseEstablishedSession()
        await #expect(throws: DeviceSessionAcquisitionError.retryable(retryAfter: nil)) { try await ready.send(body) }
        #expect(ResultRetryURLFixture.requests.withLock { $0 } == [body, body])
    }

    @Test("passive bootstrap validates the acknowledged publication, even after a late pending write")
    func passiveScriptBootstrapRejectsLatePublication() async throws {
        let fixture = try await ScriptBootstrapFixture()
        let transport = try await fixture.makeTransport(dropFirstAcknowledgementReply: true)
        let ready = try await fixture.custodian.reconcileScriptReplayBootstrap(using: transport)
        #expect(await transport.inspectCount == 2)
        #expect(await transport.acknowledgeCount == 1)
        try fixture.ledger(expected: ready.publicationID).validateExisting()

        let file = fixture.directory.directory.appending(path: "managed-script-runs.v1.json")
        try FileManager.default.removeItem(at: file)
        let late = try fixture.ledger(expected: nil).prepareForFreshPending()
        #expect(late != ready.publicationID)
        let bytes = try Data(contentsOf: file)
        await #expect(throws: ScriptReplayBootstrapError.history(.historyInvalid)) {
            try await fixture.custodian.reconcileScriptReplayBootstrap(using: transport)
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(await transport.reportedRefusals == [.historyInvalid])
        #expect(await transport.acknowledgeCount == 1)
        #expect(await fixture.custodian.hasActiveSession())
    }

    @Test("an inherited binding descriptor does not delay an acknowledged publication", arguments: [false, true])
    func passiveBootstrapWithInheritedBinding(_ lostReply: Bool) async throws {
        let fixture = try await ScriptBootstrapFixture()
        let key = try await fixture.signingKey.publicKeyX963()
        let inherited = Mutex<Int32>(-1)
        defer { inherited.withLock { if $0 >= 0 { _ = close($0) } } }
        let reader = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: fixture.directory.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            onBindingLock: { descriptor in
                inherited.withLock { $0 = fcntl(descriptor, F_DUPFD_CLOEXEC, 0) }
            }
        )
        let transport = try await fixture.makeTransport(dropFirstAcknowledgementReply: lostReply) {
            // Another read ends after the server commits but before its answer reaches the daemon.
            do {
                try reader.withScriptBootstrapBinding(verifyingWith: key) { _, _ in }
            } catch {
                Issue.record(error)
            }
        }
        let ready = try await fixture.custodian.reconcileScriptReplayBootstrap(using: transport)
        #expect(inherited.withLock { $0 >= 0 })
        #expect(await transport.acknowledgeCount == 1)
        #expect(await transport.inspectCount == (lostReply ? 2 : 1))
        #expect(await fixture.custodian.hasActiveSession())
        try fixture.ledger(expected: ready.publicationID).validateExisting()
    }

    @Test("a busy binding defers scripts until a later cycle without losing enrolment")
    func passiveBootstrapRecoversAfterBindingContention() async throws {
        let fixture = try await ScriptBootstrapFixture()
        let url = fixture.directory.directory.appending(path: ".enrollment-binding.v4.lock")
        let held = open(url.path, O_RDWR | O_CLOEXEC)
        try #require(held >= 0)
        defer { _ = close(held) }
        let transport = try await fixture.makeTransport(onAcknowledgement: {
            #expect(flock(held, LOCK_EX | LOCK_NB) == 0)
        })
        await #expect(throws: ScriptReplayBootstrapError.retry) {
            try await fixture.custodian.reconcileScriptReplayBootstrap(using: transport)
        }
        #expect(await transport.acknowledgeCount == 1)
        #expect(await fixture.custodian.hasActiveSession())

        try #require(flock(held, LOCK_UN) == 0)
        let ready = try await fixture.custodian.reconcileScriptReplayBootstrap(using: transport)
        #expect(await transport.acknowledgeCount == 1)
        #expect(await transport.inspectCount == 2)
        try fixture.ledger(expected: ready.publicationID).validateExisting()
    }

    @Test("a session that moves after acknowledgement requires a new inspection")
    func passiveScriptBootstrapRechecksGeneration() async throws {
        let fixture = try await ScriptBootstrapFixture()
        let transport = try await fixture.makeTransport(onAcknowledgement: {
            await fixture.custodian.releaseEstablishedSession()
        })
        let ready = try await fixture.custodian.reconcileScriptReplayBootstrap(using: transport)
        let generations = await transport.inspectedGenerations
        #expect(generations.count == 2)
        #expect(generations.first != ready.authority.generation)
        #expect(generations.last == ready.authority.generation)
        try fixture.ledger(expected: ready.publicationID).validateExisting()
    }

    @Test("terminal acknowledgement refuses only the binding that sent it, without a second inspection")
    func passiveScriptBootstrapTerminalAcknowledgement() async throws {
        for bindingMoved in [false, true] {
            let fixture = try await ScriptBootstrapFixture(origin: "https://script-bootstrap.example.invalid")
            let publicKey = try await fixture.signingKey.publicKeyX963()
            let moved = try await binding(
                signingKey: fixture.signingKey, origin: fixture.enrolled.origin, deviceAuthorityVersion: 2
            )
            let message = try fixture.directory.store.signingMessage(for: moved)
            let signature = try await fixture.signingKey.sign(message, purpose: .deviceEnrollmentCommitmentV1)
            let ledger = fixture.directory.directory.appending(path: "managed-script-runs.v1.json")
            let ledgerAtAcknowledgement = Mutex<Data?>(nil)
            TerminalScriptBootstrapURLFixture.prepare {
                // Both local leases must be free when the real port dispatches acknowledgement.
                let bytes = try fixture.directory.store.withScriptBootstrapBinding(verifyingWith: publicKey) { _, _ in
                    try Data(contentsOf: ledger)
                }
                ledgerAtAcknowledgement.withLock { $0 = bytes }
                if bindingMoved {
                    try FileManager.default.removeItem(at: fixture.directory.v4URL)
                    try fixture.directory.store.persist(moved, signature: signature, verifyingWith: publicKey)
                }
            }
            defer { TerminalScriptBootstrapURLFixture.prepare(nil) }
            let transport = try URLSessionAgentHTTPTransport(
                baseOrigin: #require(URL(string: fixture.enrolled.origin)),
                protocolClasses: [TerminalScriptBootstrapURLFixture.self]
            )
            let port = ScriptReplayBootstrapPortAdapter(transport: transport)
            let expected: ScriptReplayBootstrapError = bindingMoved ? .retry : .refused
            await #expect(throws: expected) {
                try await fixture.custodian.reconcileScriptReplayBootstrap(using: port)
            }
            #expect(TerminalScriptBootstrapURLFixture.operations == ["inspect", "acknowledge"])
            let beforeRefusal = try #require(ledgerAtAcknowledgement.withLock { $0 })
            #expect(try Data(contentsOf: ledger) == beforeRefusal)
            #expect(try fixture.directory.store.read(verifyingWith: publicKey) == (bindingMoved ? moved : fixture.enrolled))
        }
    }

    @Test("passive inspection and history-report refusals belong only to the binding that sent them")
    func passiveScriptBootstrapRefusalBindingMovement() async throws {
        for scenario in ScriptBootstrapRefusalScenario.allCases {
            for bindingMoved in [false, true] {
                let fixture = try await ScriptBootstrapFixture(origin: "https://script-refusal.example.invalid")
                let port = try await scenario.makePort(fixture: fixture, bindingMoved: bindingMoved)
                defer { ScriptBootstrapRefusalURLFixture.prepare(nil) }
                let expected: ScriptReplayBootstrapError = bindingMoved ? .retry : scenario.currentError
                await #expect(throws: expected, "\(scenario) with bindingMoved=\(bindingMoved)") {
                    try await fixture.custodian.reconcileScriptReplayBootstrap(using: port)
                }
                #expect(ScriptBootstrapRefusalURLFixture.operations == scenario.operations)
                #expect(ScriptBootstrapRefusalURLFixture.checkedBothLeases)
                let publicKey = try await fixture.signingKey.publicKeyX963()
                let retained = try fixture.directory.store.read(verifyingWith: publicKey)
                #expect(retained.deviceAuthorityVersion == (bindingMoved ? 2 : 1))
                let ledger = fixture.directory.directory.appending(path: "managed-script-runs.v1.json")
                #expect(!FileManager.default.fileExists(atPath: ledger.path))
            }
        }
    }

    @Test("a startup retry after a released session remints from the stored binding")
    func establishSessionRemintsAfterReleasedSession() async throws {
        let signingKey = SigningKeyFixture()
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(results: [
            .success(try credential(0x55)),
            .success(try credential(0x66)),
        ])
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { _ in }
        )

        try await custodian.establishSession()
        await custodian.releaseEstablishedSession()
        try await custodian.establishSession()

        #expect(minter.callCount == 2)
        #expect(starter.beginCount == 0)
        #expect(await custodian.hasActiveSession())
        #expect(logger.records.filter { $0.cause == .concurrentRun }.isEmpty)
    }

    @Test("an establishSession call made while another is still running is refused")
    func establishSessionRefusesWhileAnotherRunIsInProgress() async throws {
        let signingKey = SigningKeyFixture()
        let minter = BlockingRemintFixture()
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { _ in }
        )
        try await custodian.establishSession()
        await custodian.releaseEstablishedSession()
        // The second mint suspends inside the minter, so this run stays in progress.
        let suspended = Task { try await custodian.establishSession() }
        await minter.waitUntilRemintEntered()

        await #expect(throws: BrewMDMEnrollmentCustodyError.concurrentRun) {
            try await custodian.establishSession()
        }
        minter.releaseRemint()
        try await suspended.value

        #expect(minter.callCount == 2)
        #expect(logger.records.filter { $0.cause == .concurrentRun }.count == 1)
    }

    @Test("repeated session mint errors back off to the cap")
    func sessionMintErrorsBackOffToCap() async throws {
        let signingKey = SigningKeyFixture()
        var results: [Result<DeviceSessionCredential, Error>] = Array(
            repeating: .failure(DeviceSessionAcquisitionError.retryable(retryAfter: nil)),
            count: 10
        )
        results.append(.success(try credential(0x55)))
        let sleeps = Mutex<[UInt64]>([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: SessionMinterFixture(results: results),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } },
            jitter: { $0 }
        )

        try await custodian.establishSession()

        #expect(sleeps.withLock { $0 } == [5, 10, 20, 40, 80, 160, 300, 300, 300, 300])
    }

    @Test("the error backoff restarts from its base after a successful mint")
    func sessionMintBackoffResetsAfterSuccess() async throws {
        let signingKey = SigningKeyFixture()
        let failure: Result<DeviceSessionCredential, Error> =
            .failure(DeviceSessionAcquisitionError.retryable(retryAfter: nil))
        let sleeps = Mutex<[UInt64]>([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: SessionMinterFixture(results: [
                failure, failure, failure,
                .success(try credential(0x55)),
                failure,
                .success(try credential(0x66)),
            ]),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } },
            jitter: { $0 }
        )

        try await custodian.establishSession()
        await custodian.releaseEstablishedSession()
        try await custodian.establishSession()

        #expect(sleeps.withLock { $0 } == [5, 10, 20, 5])
    }

    @Test("established session remains leased until policy bootstrap releases it")
    func reportingAcquisitionLeasesEstablishedSessionUntilRelease() async throws {
        let signingKey = SigningKeyFixture()
        let minter = SessionMinterFixture(results: [
            .success(try credential(0x55)),
            .success(try credential(0x66)),
        ])
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { _ in }
        )
        try await custodian.establishSession()

        let first = try await custodian.acquireSession()
        let retry = try await custodian.acquireSession()
        await custodian.releaseEstablishedSession()
        let reminted = try await custodian.acquireSession()

        #expect(minter.callCount == 2)
        #expect(first.withUnsafeBytes { Data($0) }
            == Data(repeating: 0x55, count: DeviceAuthenticationV2Limits.credentialBytes))
        #expect(retry.withUnsafeBytes { Data($0) }
            == Data(repeating: 0x55, count: DeviceAuthenticationV2Limits.credentialBytes))
        #expect(reminted.withUnsafeBytes { Data($0) }
            == Data(repeating: 0x66, count: DeviceAuthenticationV2Limits.credentialBytes))
    }

    @Test("a cached session is not handed out once its server-side idle timer could have run out")
    func cachedSessionIsNotReusedPastTheIdleWindow() async throws {
        // macos-agent#46: the endpoint-update poll interval and the device
        // session idle lifetime are both 300 seconds, so a poller that slept one
        // interval and then reused the cached credential raced that credential's
        // expiry every time. Frequent consumers kept the cache warm and never
        // noticed; the slowest one paid, and the 401-then-retry that usually
        // rescued it read as routine token refresh.
        let signingKey = SigningKeyFixture()
        let minter = SessionMinterFixture(results: [
            .success(try credential(0x55)),
            .success(try credential(0x66)),
        ])
        let clock = Mutex<UInt64>(1_000_000)
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            logger: EndpointLogRecorder(),
            sleep: { _ in },
            now: { clock.withLock { $0 } }
        )
        try await custodian.establishSession()

        let first = try await custodian.acquireSession()
        #expect(minter.callCount == 1)

        // A consumer arriving inside the window reuses it, and doing so is what
        // keeps the server's idle timer alive.
        let touchInterval = UInt64(DeviceAuthenticationV2Limits.deviceSessionIdleTouchIntervalSeconds)
        clock.withLock { $0 += touchInterval }
        let warm = try await custodian.acquireSession()
        #expect(minter.callCount == 1)
        #expect(warm.withUnsafeBytes { Data($0) } == first.withUnsafeBytes { Data($0) })

        // The endpoint-update poller's own cadence is the case that must never
        // reuse. Asserting against the real poll floor pins the two constants
        // against each other, so making them equal again fails here.
        clock.withLock { $0 += UInt64(EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds) }
        let afterPollInterval = try await custodian.acquireSession()
        #expect(minter.callCount == 2)
        #expect(
            afterPollInterval.withUnsafeBytes { Data($0) }
                == Data(repeating: 0x66, count: DeviceAuthenticationV2Limits.credentialBytes)
        )
    }

    @Test("concurrent reporting acquisitions share one remint after rejection")
    func concurrentReportingAcquisitionsShareOneRemintAfterRejection() async throws {
        let signingKey = SigningKeyFixture()
        let keyProvider = ConcurrentAcquisitionKeyProviderFixture(signingKey)
        let rejected = try credential(0x55)
        let minter = SessionMinterFixture(results: [
            .success(rejected),
            .success(try credential(0x66)),
            .success(try credential(0x77)),
        ])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: keyProvider,
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )
        try await custodian.establishSession()
        await custodian.invalidateSession(rejectedCredential: rejected)

        async let first = custodian.acquireSession()
        async let second = custodian.acquireSession()
        let credentials = try await [first, second]

        #expect(minter.callCount == 2)
        #expect(credentials.allSatisfy {
            $0.withUnsafeBytes { Data($0) }
                == Data(repeating: 0x66, count: DeviceAuthenticationV2Limits.credentialBytes)
        })
        #expect(await custodian.hasActiveSession())

        await custodian.invalidateSession(rejectedCredential: rejected)
        #expect(await custodian.hasActiveSession())
        #expect(minter.callCount == 2)
    }

    @Test("inventory unauthorized invalidates cached authority before reacquisition")
    func inventoryUnauthorizedInvalidatesCachedAuthorityBeforeReacquisition() async throws {
        let signingKey = SigningKeyFixture()
        let initial = try credential(0x55)
        let reminted = try credential(0x66)
        let minter = SessionMinterFixture(results: [
            .success(initial),
            .success(reminted),
        ])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )
        try await custodian.establishSession()
        let transport = ExpiredSessionInventoryTransport(rejected: initial)
        let client = HomebrewInventoryReportClient(
            collect: { try sessionRepairInventorySnapshot() },
            sessionAcquirer: custodian,
            transport: transport,
            sleep: { _ in }
        )

        _ = try await client.report()

        #expect(minter.callCount == 2)
        let credentials = await transport.credentials
        #expect(credentials.count == 2)
        #expect(credentials[0] === initial)
        #expect(credentials[1] === reminted)
    }

    @Test("cancelling a shared-remint follower does not wait for or cancel the leader")
    func cancellingSharedRemintFollowerIsIndependent() async throws {
        let signingKey = SigningKeyFixture()
        let minter = BlockingRemintFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )
        try await custodian.establishSession()
        await custodian.releaseEstablishedSession()

        let leader = Task { try await custodian.acquireSession() }
        await minter.waitUntilRemintEntered()
        let follower = Task { try await custodian.acquireSession() }
        follower.cancel()
        let watchdogFired = Mutex(false)
        let watchdog = Task {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            watchdogFired.withLock { $0 = true }
            minter.releaseRemint()
        }

        let followerResult = await follower.result
        watchdog.cancel()
        #expect(!watchdogFired.withLock { $0 })
        switch followerResult {
        case .failure(let error):
            #expect(error as? DeviceSessionAcquisitionError == .cancelled)
        case .success:
            Issue.record("cancelled shared-remint follower received a credential")
        }

        minter.releaseRemint()
        let credential = try await leader.value
        #expect(credential.withUnsafeBytes { Data($0) }
            == Data(repeating: 0x66, count: DeviceAuthenticationV2Limits.credentialBytes))
        #expect(minter.callCount == 2)
    }

    @Test("a configured approval origin never enters the enrollment binding")
    func bindingKeepsAPIOriginUnderApprovalOrigin() async throws {
        let bindings = BindingStoreFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(
                try configuration(approvalOrigin: "https://approve.example")
            ),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: EnrollmentStarterFixture([
                try PendingEnrollmentFixture(
                    locatorCode: "01HJKMNP",
                    completionResults: [.success(try issuedResult())]
                ),
            ]),
            bindingStore: bindings,
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        try await custodian.establishSession()

        let stored = try #require(bindings.binding)
        let reportingOrigin = try await custodian.reportingOrigin()
        #expect(stored.origin == "https://brewmdm.uk")
        #expect(reportingOrigin.absoluteString == "https://brewmdm.uk")
    }

    @Test("an approval origin change neither conflicts with nor moves an enrolled binding")
    func approvalOriginChangeKeepsBinding() async throws {
        let signingKey = SigningKeyFixture()
        let starter = EnrollmentStarterFixture([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ChangingConfigurationReaderFixture([
                try configuration(),
                try configuration(approvalOrigin: "https://approve.example"),
                try configuration(approvalOrigin: "https://other.example"),
            ]),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: SessionMinterFixture(credential: try credential(0x55)),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        try await custodian.establishSession()
        _ = try await custodian.acquireSession()
        let reportingOrigin = try await custodian.reportingOrigin()

        #expect(reportingOrigin.absoluteString == "https://brewmdm.uk")
        #expect(starter.beginCount == 0)
    }

    @Test("an approval origin equal to the bound origin does not admit another API origin")
    func approvalOriginCannotStandInForAPIOrigin() async throws {
        let signingKey = SigningKeyFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(BrewMDMEnrollmentConfiguration(
                origin: try EnrollmentOrigin(URL(string: "https://other.example")!),
                approvalOrigin: try EnrollmentApprovalOrigin("https://brewmdm.uk"),
                proposedDeviceName: "Build Mac",
                proposedPlacement: "engineering/macos"
            )),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: SessionMinterFixture(credential: try credential(0x55)),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        await #expect(throws: BrewMDMEnrollmentCustodyError.bindingConflict) {
            try await custodian.establishSession()
        }
    }

    @Test("reporting acquisition fails closed if the canonical origin changes")
    func reportingAcquisitionRejectsOriginChange() async throws {
        let signingKey = SigningKeyFixture()
        let configurations = ChangingConfigurationReaderFixture([
            try configuration(),
            BrewMDMEnrollmentConfiguration(
                origin: try EnrollmentOrigin(URL(string: "https://other.example")!),
                proposedDeviceName: "Build Mac",
                proposedPlacement: "engineering/macos"
            ),
        ])
        let minter = SessionMinterFixture(results: [
            .success(try credential(0x55)),
            .success(try credential(0x66)),
        ])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: configurations,
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )
        try await custodian.establishSession()

        await #expect(throws: DeviceSessionAcquisitionError.terminal) {
            _ = try await custodian.acquireSession()
        }
        #expect(minter.callCount == 1)
    }

    @Test("reporting transport origin comes from the revalidated immutable binding")
    func reportingOriginRejectsConfigurationChange() async throws {
        let signingKey = SigningKeyFixture()
        let configurations = ChangingConfigurationReaderFixture([
            try configuration(),
            BrewMDMEnrollmentConfiguration(
                origin: try EnrollmentOrigin(URL(string: "https://other.example")!),
                proposedDeviceName: "Build Mac",
                proposedPlacement: "engineering/macos"
            ),
        ])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: configurations,
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: SessionMinterFixture(results: [
                .success(try credential(0x55)),
            ]),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )
        try await custodian.establishSession()

        await #expect(throws: DeviceSessionAcquisitionError.terminal) {
            _ = try await custodian.reportingOrigin()
        }
    }

    @Test("an existing binding retries session remint without creating a claim")
    func retriesSessionRemintAfterRestart() async throws {
        let signingKey = SigningKeyFixture()
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(results: [
            .failure(SessionMinterFixtureError.unavailable),
            .success(try credential(0x55)),
        ])
        let sleeps = Mutex<[UInt64]>([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } },
            jitter: halfCeilingJitter
        )

        try await custodian.establishSession()

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 2)
        #expect(sleeps.withLock { $0 } == [2])
        #expect(await custodian.hasActiveSession())
    }

    @Test("one displaced session challenge retries quietly before startup succeeds")
    func treatsOneRetryableSessionRefusalAsTransient() async throws {
        let signingKey = SigningKeyFixture()
        let retryAfter = DeviceSessionRetryAfter(delaySeconds: 600)
        let minter = SessionMinterFixture(results: [
            .failure(DeviceSessionAcquisitionError.retryable(retryAfter: retryAfter)),
            .success(try credential(0x55)),
        ])
        let logger = EndpointLogRecorder()
        let sleeps = Mutex<[UInt64]>([])
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } }
        )

        try await custodian.establishSession()

        #expect(logger.records == [
            BrewMDMEndpointLogRecord(component: .daemon, event: .enrollmentAttempt),
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .sessionRetryScheduled,
                cause: .sessionTransient
            ),
            BrewMDMEndpointLogRecord(component: .daemon, event: .sessionEstablished),
        ])
        #expect(sleeps.withLock { $0 } == [600])
        #expect(logger.records.allSatisfy { !$0.message.contains("600") })
        #expect(!logger.records.contains { $0.level == .error })
    }

    @Test("a repeated retryable session refusal becomes a loud bounded persistent signal")
    func escalatesPersistentRetryableSessionRefusal() async throws {
        let signingKey = SigningKeyFixture()
        let retryAfter = DeviceSessionRetryAfter(delaySeconds: 600)
        let minter = SessionMinterFixture(results: [
            .failure(DeviceSessionAcquisitionError.retryable(retryAfter: nil)),
            .failure(DeviceSessionAcquisitionError.retryable(retryAfter: retryAfter)),
        ])
        let sleeps = Mutex<[UInt64]>([])
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { seconds in
                let attempt = sleeps.withLock { values in
                    values.append(seconds)
                    return values.count
                }
                if attempt == 2 { throw CancellationError() }
            },
            jitter: halfCeilingJitter
        )

        await #expect(throws: CancellationError.self) {
            try await custodian.establishSession()
        }

        #expect(logger.records == [
            BrewMDMEndpointLogRecord(component: .daemon, event: .enrollmentAttempt),
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .sessionRetryScheduled,
                cause: .sessionTransient
            ),
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .enrollmentRefused,
                cause: .sessionPersistent
            ),
        ])
        #expect(logger.records.last?.level == .error)
        // Second wait: Retry-After 600 exceeds the 10 s ceiling, so it is honoured.
        #expect(sleeps.withLock { $0 } == [2, 600])
        #expect(logger.records.allSatisfy { !$0.message.contains("600") })
    }

    @Test("a terminal session refusal is immediately loud with a bounded cause")
    func keepsTerminalSessionRefusalLoud() async throws {
        let signingKey = SigningKeyFixture()
        let logger = EndpointLogRecorder()
        let statuses = StatusUpdaterFixture()
        let sleeps = Mutex(0)
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: SessionMinterFixture(results: [
                .failure(DeviceSessionAcquisitionError.terminal),
            ]),
            statusUpdater: statuses,
            logger: logger,
            sleep: { _ in
                sleeps.withLock { $0 += 1 }
                throw UnexpectedRetryError()
            }
        )

        await #expect(throws: DeviceSessionAcquisitionError.terminal) {
            try await custodian.establishSession()
        }

        #expect(logger.records == [
            BrewMDMEndpointLogRecord(component: .daemon, event: .enrollmentAttempt),
            BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .enrollmentRefused,
                cause: .sessionTerminal
            ),
        ])
        #expect(logger.records.last?.level == .error)
        #expect(sleeps.withLock { $0 } == 0)
        #expect(statuses.snapshots.last?.state == .failedClosed)
        #expect(!(await custodian.hasActiveSession()))
    }

    @Test("cancellation escapes an existing-binding session retry without enrollment")
    func cancelsSessionRemintAfterRestart() async throws {
        let signingKey = SigningKeyFixture()
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(results: [
            .failure(SessionMinterFixtureError.unavailable),
        ])
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: statuses,
            sleep: { _ in throw CancellationError() }
        )

        await #expect(throws: CancellationError.self) {
            try await custodian.establishSession()
        }

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 1)
        #expect(!(await custodian.hasActiveSession()))
        #expect(statuses.snapshots.isEmpty)
    }

    @Test("a post-enrollment session dependency failure never creates another claim")
    func retriesSessionMintAfterPersistedEnrollment() async throws {
        let first = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.success(try issuedResult(sessionCredential: nil))]
        )
        let second = try PendingEnrollmentFixture(
            locatorCode: "02HJKMNP",
            completionResults: [.success(try issuedResult())]
        )
        let starter = EnrollmentStarterFixture([first, second])
        let minter = SessionMinterFixture(results: [
            .failure(SessionMinterFixtureError.unavailable),
            .success(try credential(0x55)),
        ])
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            logger: logger,
            sleep: { _ in }
        )

        try await custodian.establishSession()

        #expect(starter.beginCount == 1)
        #expect(first.completionCount == 1)
        #expect(second.completionCount == 0)
        #expect(minter.callCount == 2)
        #expect(await custodian.hasActiveSession())
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .enrollmentRefused,
            cause: .sessionUnavailable
        )))
        #expect(logger.records.last?.event == .sessionEstablished)
    }

    @Test("an ambiguously reported binding publication never creates another claim")
    func resolvesAmbiguousBindingPersistenceBeforeClaimCreation() async throws {
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.success(try issuedResult(sessionCredential: nil))]
        )
        let starter = EnrollmentStarterFixture([pending])
        let bindings = AmbiguousBindingStoreFixture()
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter,
            bindingStore: bindings,
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in throw UnexpectedRetryError() }
        )

        try await custodian.establishSession()

        #expect(starter.beginCount == 1)
        #expect(bindings.persistCount == 1)
        #expect(minter.callCount == 1)
        #expect(await custodian.hasActiveSession())
    }

    @Test("an absent ambiguous read-back retries the completed enrollment binding")
    func retriesBindingPersistenceWithoutRepeatingEnrollment() async throws {
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.success(try issuedResult(sessionCredential: nil))]
        )
        let starter = EnrollmentStarterFixture([pending])
        let bindings = AbsentThenSuccessfulBindingStoreFixture()
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter,
            bindingStore: bindings,
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        try await custodian.establishSession()

        #expect(starter.beginCount == 1)
        #expect(pending.completionCount == 1)
        #expect(bindings.persistCount == 2)
        #expect(minter.callCount == 1)
        #expect(await custodian.hasActiveSession())
    }

    @Test("a conflicting ambiguous read-back fails closed without repeating enrollment")
    func rejectsConflictingBindingAfterPersistenceFailure() async throws {
        let signingKey = SigningKeyFixture()
        let conflicting = try BrewMDMEnrollmentBinding(
            origin: "https://brewmdm.uk",
            instanceID: instanceID,
            deviceID: "123e4567-e89b-42d3-a456-426614174099",
            keyID: keyID,
            keyFingerprint: Data(SHA256.hash(data: try await signingKey.publicKeyX963())),
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: 1,
            platform: "macos",
            homebrewPrefix: "/opt/homebrew"
        )
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.success(try issuedResult(sessionCredential: nil))]
        )
        let starter = EnrollmentStarterFixture([pending])
        let bindings = FailedPersistenceReadbackFixture(.success(conflicting))
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: bindings,
            sessionMinter: minter,
            statusUpdater: statuses,
            sleep: { _ in throw UnexpectedRetryError() }
        )

        await #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try await custodian.establishSession()
        }

        #expect(starter.beginCount == 1)
        #expect(pending.completionCount == 1)
        #expect(bindings.persistCount == 1)
        #expect(minter.callCount == 0)
        #expect(!(await custodian.hasActiveSession()))
        #expect(statuses.snapshots.last?.state == .failedClosed)
    }

    @Test(
        "corrupt or unsafe ambiguous read-back fails closed without repeating enrollment",
        arguments: [
            BrewMDMEnrollmentBindingError.corrupt,
            BrewMDMEnrollmentBindingError.unsafeRecord,
        ]
    )
    func rejectsUntrustworthyBindingAfterPersistenceFailure(
        _ readbackError: BrewMDMEnrollmentBindingError
    ) async throws {
        let pending = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [.success(try issuedResult(sessionCredential: nil))]
        )
        let starter = EnrollmentStarterFixture([pending])
        let bindings = FailedPersistenceReadbackFixture(.failure(readbackError))
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter,
            bindingStore: bindings,
            sessionMinter: minter,
            statusUpdater: statuses,
            sleep: { _ in throw UnexpectedRetryError() }
        )

        await #expect(throws: readbackError) {
            try await custodian.establishSession()
        }

        #expect(starter.beginCount == 1)
        #expect(pending.completionCount == 1)
        #expect(bindings.persistCount == 1)
        #expect(minter.callCount == 0)
        #expect(!(await custodian.hasActiveSession()))
        #expect(statuses.snapshots.last?.state == .failedClosed)
    }

    @Test("origin or key-binding changes fail closed before any network authority")
    func bindingChangeFailsClosed() async throws {
        let signingKey = SigningKeyFixture()
        let conflicting = try BrewMDMEnrollmentBinding(
            origin: "https://other.example",
            instanceID: instanceID,
            deviceID: deviceID,
            keyID: keyID,
            keyFingerprint: Data(SHA256.hash(data: try await signingKey.publicKeyX963())),
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: 1,
            platform: "macos",
            homebrewPrefix: "/opt/homebrew"
        )
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(conflicting),
            sessionMinter: minter,
            statusUpdater: statuses,
            sleep: { _ in }
        )

        await #expect(throws: BrewMDMEnrollmentCustodyError.bindingConflict) {
            try await custodian.establishSession()
        }

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 0)
        #expect(statuses.snapshots.last?.state == .failedClosed)
    }

    @Test(
        "an invalid or unsafe configuration fails closed even on an enrolled Mac",
        arguments: [
            BrewMDMEnrollmentConfigurationError.invalid,
            BrewMDMEnrollmentConfigurationError.unsafeRecord,
        ]
    )
    func configurationFailureFailsClosed(
        _ failure: BrewMDMEnrollmentConfigurationError
    ) async throws {
        let signingKey = SigningKeyFixture()
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: FailingConfigurationReaderFixture(failure),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(try await binding(signingKey: signingKey)),
            sessionMinter: minter,
            statusUpdater: statuses,
            sleep: { _ in throw UnexpectedRetryError() }
        )

        await #expect(throws: failure) {
            try await custodian.establishSession()
        }

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 0)
        #expect(!(await custodian.hasActiveSession()))
        #expect(statuses.snapshots.map(\.state) == [.failedClosed])
    }

    @Test("an unenrolled Mac with no configuration waits without failing closed")
    func unconfiguredMacWaits() async throws {
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let statuses = StatusUpdaterFixture()
        let logger = EndpointLogRecorder()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: FailingConfigurationReaderFixture(BrewMDMEnrollmentNotConfigured()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: minter,
            statusUpdater: statuses,
            logger: logger,
            sleep: { _ in throw UnexpectedRetryError() }
        )

        for _ in 0..<2 {
            await #expect(throws: BrewMDMEnrollmentNotConfigured.self) {
                try await custodian.establishSession()
            }
        }

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 0)
        #expect(!(await custodian.hasActiveSession()))
        #expect(statuses.snapshots.map(\.state) == [.notConfigured, .notConfigured])
        // The wait is one attempt in the log however often the configuration is read again.
        #expect(logger.records.map(\.message) == ["event=enrollment-attempt"])
    }

    @Test("a waiting Mac enrols on the first read that finds a configuration")
    func waitingMacEnrolsWhenConfigured() async throws {
        let issued = try issuedResult()
        let managed = try PendingEnrollmentFixture(
            locatorCode: "01HJKMNP",
            completionResults: [
                .success(EnrollmentResult(
                    receipt: issued.receipt, platformPrefix: issued.platformPrefix,
                    credentialState: issued.credentialState, sessionCredential: issued.sessionCredential,
                    approvalProvenance: .organisationalAuthorisation
                )),
            ]
        )
        let interactive = try PendingEnrollmentFixture(locatorCode: "12HJKMNP", completionResults: [.success(issued)])
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive)
        let bindings = BindingStoreFixture()
        let statuses = StatusUpdaterFixture()
        let material = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let config = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac SERIAL0001",
            proposedPlacement: nil, enrollmentTokenSource: .profile
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: SequencedConfigurationReaderFixture([
                .failure(BrewMDMEnrollmentNotConfigured()), .success(config),
            ]),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: bindings, sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: statuses, sleep: { _ in throw UnexpectedRetryError() },
            managedEnrollmentToken: { origin in origin == "https://brewmdm.uk" ? material : nil }
        )

        await #expect(throws: BrewMDMEnrollmentNotConfigured.self) {
            try await custodian.establishSession()
        }
        #expect(starter.events.withLock { $0 }.isEmpty)
        try await custodian.establishSession()

        // The forced token is read at the claim and never staged or removed as a file.
        #expect(starter.events.withLock { $0 } == ["managed"])
        #expect(interactive.preapprovalCount == 0)
        #expect(bindings.binding?.origin == "https://brewmdm.uk")
        #expect(bindings.binding?.approvalProvenance == .organisationalAuthorisation)
        #expect(statuses.snapshots.first?.state == .notConfigured)
        #expect(statuses.snapshots.last?.state == .enrolled)
        #expect(!statuses.snapshots.map(\.state).contains(.failedClosed))
        #expect(await custodian.hasActiveSession())
    }

    @Test("a waiting Mac uses a profile token that arrives after its first claim")
    func waitingMacUsesALaterToken() async throws {
        let issued = try issuedResult()
        let managed = try PendingEnrollmentFixture(locatorCode: "01HJKMNP", completionResults: [.success(issued)])
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP", completionResults: [.failure(EnrollmentTransportError.terminal)]
        )
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive)
        let material = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let config = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac",
            proposedPlacement: nil, enrollmentTokenSource: .profile
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(config),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(), sleep: { _ in },
            // The profile has no token until the Mac has started waiting.
            managedEnrollmentToken: { _ in starter.events.withLock { $0.contains("interactive") } ? material : nil }
        )

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0 } == ["interactive", "managed"])
        #expect(await custodian.hasActiveSession())
    }

    @Test("a profile token that arrives while the Mac waits for approval is claimed at once")
    func approvalWaitGivesWayToALaterToken() async throws {
        let issued = try issuedResult()
        let managed = try PendingEnrollmentFixture(locatorCode: "01HJKMNP", completionResults: [.success(issued)])
        // The claim waits for approval for a while, and would be approved in the end.
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP",
            completionResults: [
                .failure(EnrollmentTransportError.retryable(.completion)),
                .failure(EnrollmentTransportError.retryable(.completion)), .success(issued),
            ]
        )
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive)
        let material = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let config = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac",
            proposedPlacement: nil, enrollmentTokenSource: .profile
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(config),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(), sleep: { _ in },
            managedEnrollmentToken: { _ in starter.events.withLock { $0.contains("interactive") } ? material : nil }
        )

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0 } == ["interactive", "managed"])
        #expect(interactive.completionCount == 1)
        #expect(await custodian.hasActiveSession())
    }

    @Test("a token already offered does not end a wait for approval")
    func approvalWaitKeepsAnOfferedToken() async throws {
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP",
            completionResults: [
                .failure(EnrollmentTransportError.retryable(.completion)),
                .failure(EnrollmentTransportError.retryable(.completion)), .success(try issuedResult()),
            ]
        )
        // Every try of the token claim fails, so the token stays usable and unsettled.
        let starter = ManagedStarterFixture(managed: nil, interactive: interactive, claimFailure: { _ in
            .retryable(.preapproval)
        })
        let custodian = try tokenCustodian(starter, sleep: { _ in })

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0.filter { $0 == "interactive" }.count } == 1)
        #expect(interactive.completionCount == 3)
        #expect(await custodian.hasActiveSession())
    }

    @Test("a waiting Mac reads a configuration that gains a token source")
    func waitingMacRereadsItsConfiguration() async throws {
        let issued = try issuedResult()
        let managed = try PendingEnrollmentFixture(locatorCode: "01HJKMNP", completionResults: [.success(issued)])
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP", completionResults: [.failure(EnrollmentTransportError.terminal)]
        )
        let starter = ManagedStarterFixture(managed: managed, interactive: interactive)
        let material = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let later = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac",
            proposedPlacement: nil, enrollmentTokenSource: .profile
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: SequencedConfigurationReaderFixture([
                .success(try configuration()), .success(later),
            ]),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(), sleep: { _ in },
            managedEnrollmentToken: { _ in material }
        )

        try await custodian.establishSession()

        // The first configuration names no source, so its staged file is removed.
        #expect(starter.events.withLock { $0 } == ["remove", "interactive", "managed"])
        #expect(await custodian.hasActiveSession())
    }

    @Test("a refused token is not offered again however often the claim is replaced")
    func refusedTokenIsOfferedOnce() async throws {
        let issued = try issuedResult()
        let interactive = try PendingEnrollmentFixture(
            locatorCode: "12HJKMNP",
            completionResults: [
                .failure(EnrollmentTransportError.terminal),
                .failure(EnrollmentTransportError.terminal),
                .success(issued),
            ]
        )
        // No managed capability: the server refuses the token.
        let starter = ManagedStarterFixture(managed: nil, interactive: interactive)
        let material = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let config = BrewMDMEnrollmentConfiguration(
            origin: try configuration().origin, proposedDeviceName: "Build Mac",
            proposedPlacement: nil, enrollmentTokenSource: .profile
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(config),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter, preauthorisationConsumer: starter,
            bindingStore: BindingStoreFixture(),
            sessionMinter: SessionMinterFixture(credential: try credential(0x44)),
            statusUpdater: StatusUpdaterFixture(), sleep: { _ in },
            managedEnrollmentToken: { _ in material }
        )

        try await custodian.establishSession()

        #expect(starter.events.withLock { $0 } == ["managed", "interactive", "interactive", "interactive"])
    }

    @Test("an enrolled Mac with no configuration starts a session at its bound origin")
    func enrolledMacWithoutConfigurationUsesBinding() async throws {
        let signingKey = SigningKeyFixture()
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: FailingConfigurationReaderFixture(BrewMDMEnrollmentNotConfigured()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(
                try await binding(signingKey: signingKey, origin: "https://bound.example")
            ),
            sessionMinter: minter,
            statusUpdater: statuses,
            sleep: { _ in throw UnexpectedRetryError() }
        )

        try await custodian.establishSession()
        _ = try await custodian.acquireSession()
        let reportingOrigin = try await custodian.reportingOrigin()

        #expect(reportingOrigin.absoluteString == "https://bound.example")
        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 1)
        #expect(statuses.snapshots.map(\.state) == [.enrolled])
    }

    @Test("a binding for another key is refused even with no configuration to compare")
    func unconfiguredBindingForAnotherKeyFailsClosed() async throws {
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let statuses = StatusUpdaterFixture()
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: FailingConfigurationReaderFixture(BrewMDMEnrollmentNotConfigured()),
            keyProvider: KeyProviderFixture(SigningKeyFixture()),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(try await binding(signingKey: SigningKeyFixture())),
            sessionMinter: minter,
            statusUpdater: statuses,
            sleep: { _ in throw UnexpectedRetryError() }
        )

        await #expect(throws: BrewMDMEnrollmentCustodyError.bindingConflict) {
            try await custodian.establishSession()
        }

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 0)
        #expect(statuses.snapshots.map(\.state) == [.failedClosed])
    }

    @Test("a later session cannot replace the enrolled platform-prefix authority")
    func sessionPlatformPrefixChangeFailsClosed() async throws {
        let signingKey = SigningKeyFixture()
        let conflicting = try BrewMDMEnrollmentBinding(
            origin: "https://brewmdm.uk",
            instanceID: instanceID,
            deviceID: deviceID,
            keyID: keyID,
            keyFingerprint: Data(SHA256.hash(data: try await signingKey.publicKeyX963())),
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: 1,
            platform: "linux",
            homebrewPrefix: "/home/linuxbrew/.linuxbrew"
        )
        let starter = EnrollmentStarterFixture([])
        let minter = SessionMinterFixture(credential: try credential(0x55))
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration()),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: starter,
            bindingStore: BindingStoreFixture(conflicting),
            sessionMinter: minter,
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )

        await #expect(throws: BrewMDMEnrollmentCustodyError.bindingConflict) {
            try await custodian.establishSession()
        }

        #expect(starter.beginCount == 0)
        #expect(minter.callCount == 0)
    }
}

private let instanceID = "123e4567-e89b-42d3-a456-426614174000"
private let deviceID = "123e4567-e89b-42d3-a456-426614174002"
private let keyID = "123e4567-e89b-42d3-a456-426614174003"

private let legacyV2BindingBase64 =
    "Qk1CAgASaHR0cHM6Ly9icmV3bWRtLnVrACQxMjNlNDU2Ny1lODliLTQyZDMtYTQ1Ni00MjY2MTQxNzQwMDAAJDEyM2U0NTY3LWU4OWItNDJkMy1hNDU2LTQyNjYxNDE3NDAwMgAkMTIzZTQ1NjctZTg5Yi00MmQzLWE0NTYtNDI2NjE0MTc0MDAzACBaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWgAIAAAAAAAAAAEAAQEACAAAAAAAAAABpM0uiVR0+2Mrb7KiPpEaYzRUMq5U4i1gjlIuqiODIG8="

private let legacyV3BindingBase64 =
    "Qk1CAwASaHR0cHM6Ly9icmV3bWRtLnVrACQxMjNlNDU2Ny1lODliLTQyZDMtYTQ1Ni00MjY2MTQxNzQwMDAAJDEyM2U0NTY3LWU4OWItNDJkMy1hNDU2LTQyNjYxNDE3NDAwMgAkMTIzZTQ1NjctZTg5Yi00MmQzLWE0NTYtNDI2NjE0MTc0MDAzACBaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWgAIAAAAAAAAAAEAAQEACAAAAAAAAAABAAVtYWNvcwANL29wdC9ob21lYnJld/tnZ7y5Q5beqwqv7fj7wg/W9LxLrzAHbGHaOrbXSYzf"

private final class LegacyV2EnrollmentDirectoryFixture: Sendable {
    let directory: URL
    let legacyURL: URL
    let legacyV3URL: URL
    let v4URL: URL
    let store: DarwinBrewMDMEnrollmentBindingStore

    init() throws {
        let createdDirectory = URL(
            filePath: "/private/tmp",
            directoryHint: .isDirectory
        ).appending(
            path: "brewmdm-legacy-v2-enrollment-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        directory = createdDirectory
        legacyURL = createdDirectory.appending(path: "enrollment-binding.v2")
        legacyV3URL = createdDirectory.appending(path: "enrollment-binding.v3")
        v4URL = createdDirectory.appending(path: "enrollment-binding.v4")
        try FileManager.default.createDirectory(
            at: createdDirectory,
            withIntermediateDirectories: false
        )
        guard chown(createdDirectory.path, geteuid(), getegid()) == 0,
              chmod(createdDirectory.path, S_IRWXU) == 0
        else {
            throw BrewMDMEnrollmentBindingError.unsafeRecord
        }
        store = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: createdDirectory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class ScriptBootstrapFixture: Sendable {
    let directory: LegacyV2EnrollmentDirectoryFixture
    let signingKey: SigningKeyFixture
    let custodian: BrewMDMEnrollmentCustodian
    let enrolled: BrewMDMEnrollmentBinding

    init(origin: String = "https://brewmdm.uk") async throws {
        let directory = try LegacyV2EnrollmentDirectoryFixture()
        let signingKey = SigningKeyFixture()
        let enrolled = try await binding(signingKey: signingKey, origin: origin)
        self.directory = directory
        self.signingKey = signingKey
        self.enrolled = enrolled
        let message = try directory.store.signingMessage(for: enrolled)
        let signature = try await signingKey.sign(message, purpose: .deviceEnrollmentCommitmentV1)
        let publicKey = try await signingKey.publicKeyX963()
        try directory.store.persist(enrolled, signature: signature, verifyingWith: publicKey)
        custodian = BrewMDMEnrollmentCustodian(
            configurationReader: ConfigurationReaderFixture(try configuration(origin: origin)),
            keyProvider: KeyProviderFixture(signingKey),
            enrollmentStarter: EnrollmentStarterFixture([]),
            bindingStore: directory.store,
            sessionMinter: SessionMinterFixture(results: [.success(try credential(0x55)), .success(try credential(0x66))]),
            statusUpdater: StatusUpdaterFixture(),
            sleep: { _ in }
        )
        try await custodian.establishSession()
    }

    func ledger(expected: String?) throws -> DarwinManagedScriptRunLedger {
        let identity = try ManagedScriptLedgerIdentity(
            origin: enrolled.origin, instanceID: enrolled.instanceID, deviceID: enrolled.deviceID
        )
        if let expected {
            return DarwinManagedScriptRunLedger(
                directory: directory.directory.path, binding: identity, expectedPublicationID: expected
            )
        }
        return DarwinManagedScriptRunLedger(directory: directory.directory.path, binding: identity)
    }

    func makeTransport(
        dropFirstAcknowledgementReply: Bool = false,
        onAcknowledgement: @escaping @Sendable () async -> Void = {}
    ) async throws -> ScriptBootstrapTransportFixture {
        let publicKey = try await signingKey.publicKeyX963()
        return ScriptBootstrapTransportFixture(
            store: directory.store, publicKey: publicKey,
            dropFirstAcknowledgementReply: dropFirstAcknowledgementReply, onAcknowledgement: onAcknowledgement
        )
    }
}

private actor ScriptBootstrapTransportFixture: ScriptReplayBootstrapReconciling {
    private struct Inspection {
        let id: UUID
        let authority: ScriptReplayBootstrapAuthority
        let session: DeviceSessionCredential
    }

    private let store: DarwinBrewMDMEnrollmentBindingStore
    private let publicKey: Data
    private let onAcknowledgement: @Sendable () async -> Void
    private var dropFirstAcknowledgementReply: Bool
    private var inspection: Inspection?
    private var publicationID: String?
    private(set) var inspectedGenerations: [UUID] = []
    private(set) var acknowledgeCount = 0
    private(set) var reportedRefusals: [ScriptReplayBootstrapStorage.Refusal] = []
    var inspectCount: Int { inspectedGenerations.count }

    init(
        store: DarwinBrewMDMEnrollmentBindingStore, publicKey: Data,
        dropFirstAcknowledgementReply: Bool, onAcknowledgement: @escaping @Sendable () async -> Void
    ) {
        self.store = store
        self.publicKey = publicKey
        self.dropFirstAcknowledgementReply = dropFirstAcknowledgementReply
        self.onAcknowledgement = onAcknowledgement
    }

    func inspect(
        authority: ScriptReplayBootstrapAuthority, session: DeviceSessionCredential
    ) throws -> ScriptReplayBootstrapInspection<UUID> {
        // A second real acquire must succeed at the synthetic network boundary.
        try store.withScriptBootstrapBinding(verifyingWith: publicKey) { _, _ in }
        inspectedGenerations.append(authority.generation)
        let fence = UUID()
        inspection = Inspection(id: fence, authority: authority, session: session)
        let disposition = publicationID.map {
            ScriptReplayBootstrapDisposition<UUID>.eligible(publicationID: $0, recoveryFence: nil)
        } ?? .pending(fence)
        return ScriptReplayBootstrapInspection(authority: authority, disposition: disposition)
    }

    func acknowledge(
        _ fence: UUID, proposal: ScriptReplayBootstrapAcknowledgement, session: DeviceSessionCredential
    ) async throws -> ScriptReplayBootstrapAcknowledgement {
        guard let inspection, inspection.id == fence, inspection.authority == proposal.authority,
              inspection.session === session, publicationID == nil else { throw ScriptReplayBootstrapError.refused }
        _ = try store.withScriptBootstrapBinding(verifyingWith: publicKey) { binding, directory in
            try ScriptReplayBootstrapStorage.reconcile(
                .validate(publicationID: proposal.publicationID), directory: directory,
                origin: binding.origin, instanceID: binding.instanceID, deviceID: binding.deviceID
            )
        }
        self.inspection = nil
        publicationID = proposal.publicationID
        acknowledgeCount += 1
        await onAcknowledgement()
        if dropFirstAcknowledgementReply {
            dropFirstAcknowledgementReply = false
            throw ScriptReplayBootstrapError.retry
        }
        return proposal
    }

    func refuse(
        _ reason: ScriptReplayBootstrapStorage.Refusal,
        authority _: ScriptReplayBootstrapAuthority, session _: DeviceSessionCredential
    ) throws {
        try store.withScriptBootstrapBinding(verifyingWith: publicKey) { _, _ in }
        reportedRefusals.append(reason)
    }
}

private final class TerminalScriptBootstrapURLFixture: URLProtocol {
    private struct State: Sendable {
        var onAcknowledgement: (@Sendable () throws -> Void)?
        var operations: [String] = []
    }

    private static let state = Mutex(State())

    static var operations: [String] { state.withLock { $0.operations } }

    static func prepare(_ onAcknowledgement: (@Sendable () throws -> Void)?) {
        state.withLock { $0 = State(onAcknowledgement: onAcknowledgement) }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let envelope = try JSONDecoder().decode([String: [String: String]].self, from: requestBody())
            guard let fields = envelope["scriptReadiness"], let operation = fields["operation"],
                  let url = request.url, url.path == "/agent/v1/scripts/results", request.httpMethod == "POST",
                  let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
                  ) else { throw URLError(.badServerResponse) }
            let (count, onAcknowledgement) = Self.state.withLock { state in
                state.operations.append(operation)
                return (state.operations.count, state.onAcknowledgement)
            }
            var reply = fields.filter { ["instanceId", "deviceId", "bindingGeneration"].contains($0.key) }
            switch operation {
            case "inspect" where count == 1:
                reply["state"] = "pending"
                reply["inspectionId"] = "10000000-0000-4000-8000-000000000004"
            case "acknowledge" where count == 2:
                try onAcknowledgement?()
                fallthrough
            case "inspect":
                // A redundant inspection would see the same refusal after it has latched.
                reply["state"] = "refused"
                reply["reason"] = "history-invalid"
            default:
                throw URLError(.badServerResponse)
            }
            let body = try JSONEncoder().encode(["scriptReadiness": reply])
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private func requestBody() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}

private enum ScriptBootstrapRefusalScenario: CaseIterable, Equatable, Sendable {
    case refusedInspection, unknownInspection, historyReport, offlineHistoryReport

    var reportsHistory: Bool { self == .historyReport || self == .offlineHistoryReport }

    var currentError: ScriptReplayBootstrapError { reportsHistory ? .history(.historyMissing) : .refused }

    var operations: [String] { reportsHistory ? ["inspect", "refuse"] : ["inspect"] }

    var inspection: [String: String] {
        switch self {
        case .refusedInspection: ["state": "refused", "reason": "history-invalid"]
        case .unknownInspection: ["state": "unknown"]
        case .historyReport, .offlineHistoryReport: [
            "state": "eligible", "publicationId": "10000000-0000-4000-8000-000000000006",
            "inspectionId": "10000000-0000-4000-8000-000000000004",
        ]
        }
    }

    func makePort(fixture: ScriptBootstrapFixture, bindingMoved: Bool) async throws -> ScriptReplayBootstrapPortAdapter {
        let publicKey = try await fixture.signingKey.publicKeyX963()
        let moved = try await binding(signingKey: fixture.signingKey, origin: fixture.enrolled.origin, deviceAuthorityVersion: 2)
        let store = fixture.directory.store
        let message = try store.signingMessage(for: moved)
        let signature = try await fixture.signingKey.sign(message, purpose: .deviceEnrollmentCommitmentV1)
        let transport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: fixture.enrolled.origin)), protocolClasses: [ScriptBootstrapRefusalURLFixture.self]
        )
        ScriptBootstrapRefusalURLFixture.prepare { [self] request in
            let inspecting = request["operation"] == "inspect"
            let reporting = request["operation"] == "refuse" && request["reason"] == "history-missing"
            if inspecting && reportsHistory { return inspection }
            guard inspecting || (reporting && reportsHistory) else { throw URLError(.badServerResponse) }

            // Move only the signed record, not the actor's cached session or generation.
            try store.withScriptBootstrapBinding(verifyingWith: publicKey) { _, _ in }
            ScriptBootstrapRefusalURLFixture.markLeasesChecked()
            if bindingMoved {
                try FileManager.default.removeItem(at: fixture.directory.v4URL)
                try store.persist(moved, signature: signature, verifyingWith: publicKey)
            }
            if self == .offlineHistoryReport { throw URLError(.resourceUnavailable) }
            return inspecting ? inspection : ["state": "refused", "reason": "history-missing"]
        }
        return ScriptReplayBootstrapPortAdapter(transport: transport)
    }
}

private final class ResultRetryURLFixture: URLProtocol {
    static let requests = Mutex<[Data]>([])
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body = scriptRequestBody(request)
        let count = Self.requests.withLock { $0.append(body); return $0.count }
        guard count == 2, let url = request.url, url.path == "/agent/v1/scripts/results",
              request.httpMethod == "POST", request.value(forHTTPHeaderField: "Authorization") != nil,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let reply = """
            {"status":"replayed","receipt":{"runId":"40000000-0000-4000-8000-000000000001",
            "acceptedAt":"2026-09-06T12:00:00Z"}}
            """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Isolated URLSession responder for the last await on each refusal path.
private final class ScriptBootstrapRefusalURLFixture: URLProtocol {
    typealias Reply = @Sendable ([String: String]) throws -> [String: String]

    private struct State: Sendable {
        let reply: Reply?
        var operations: [String] = []
        var checkedBothLeases = false
    }

    private static let state = Mutex(State(reply: nil))

    static var operations: [String] { state.withLock { $0.operations } }
    static var checkedBothLeases: Bool { state.withLock { $0.checkedBothLeases } }

    static func prepare(_ reply: Reply?) { state.withLock { $0 = State(reply: reply) } }
    static func markLeasesChecked() { state.withLock { $0.checkedBothLeases = true } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let envelope = try JSONDecoder().decode([String: [String: String]].self, from: scriptRequestBody(request))
            guard let fields = envelope["scriptReadiness"], let operation = fields["operation"],
                  let url = request.url, url.path == "/agent/v1/scripts/results", request.httpMethod == "POST",
                  let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
                  ) else { throw URLError(.badServerResponse) }
            let handler = Self.state.withLock { state in
                state.operations.append(operation)
                return state.reply
            }
            guard let handler else { throw URLError(.badServerResponse) }
            let echo = fields.filter { ["instanceId", "deviceId", "bindingGeneration"].contains($0.key) }
            let reply = try echo.merging(handler(fields)) { _, value in value }
            let body = try JSONEncoder().encode(["scriptReadiness": reply])
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

func scriptRequestBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var body = Data()
    var buffer = [UInt8](repeating: 0, count: 1_024)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { return body }
        body.append(contentsOf: buffer.prefix(count))
    }
}

private func configuration(
    approvalOrigin: String? = nil,
    origin: String = "https://brewmdm.uk"
) throws -> BrewMDMEnrollmentConfiguration {
    BrewMDMEnrollmentConfiguration(
        origin: try EnrollmentOrigin(URL(string: origin)!),
        approvalOrigin: try approvalOrigin.map { try EnrollmentApprovalOrigin($0) },
        proposedDeviceName: "Build Mac",
        proposedPlacement: "engineering/macos"
    )
}

private func binding(
    signingKey: SigningKeyFixture,
    origin: String = "https://brewmdm.uk",
    deviceAuthorityVersion: UInt64 = 1
) async throws -> BrewMDMEnrollmentBinding {
    try BrewMDMEnrollmentBinding(
        origin: origin,
        instanceID: instanceID,
        deviceID: deviceID,
        keyID: keyID,
        keyFingerprint: Data(SHA256.hash(data: try await signingKey.publicKeyX963())),
        deviceAuthorityVersion: deviceAuthorityVersion,
        expectedPolicyKeyEpoch: 1,
        platform: "macos",
        homebrewPrefix: "/opt/homebrew"
    )
}

private func issuedResult() throws -> EnrollmentResult {
    try issuedResult(sessionCredential: credential(0x33))
}

private func issuedResult(
    sessionCredential: DeviceSessionCredential?
) throws -> EnrollmentResult {
    let receipt = EnrollmentReceipt(
        instanceId: instanceID,
        deviceId: deviceID,
        keyId: keyID,
        deviceName: "Build Mac",
        placement: "engineering/macos",
        deviceAuthorityVersion: 1,
        expectedPolicyKeyEpoch: 1,
        enrolledAt: "2026-08-03T10:00:00.000Z"
    )
    let platformPrefix = try EnrollmentPlatformPrefixBinding(
        platform: "macos",
        homebrewPrefix: "/opt/homebrew"
    )
    if let sessionCredential {
        return EnrollmentResult(
            receipt: receipt,
            platformPrefix: platformPrefix,
            sessionCredential: sessionCredential
        )
    }
    return EnrollmentResult(receipt: receipt, platformPrefix: platformPrefix)
}

private func credential(_ byte: UInt8) throws -> DeviceSessionCredential {
    try DeviceSessionCredential(
        bytes: Data(
            repeating: byte,
            count: DeviceAuthenticationV2Limits.credentialBytes
        )
    )
}

private final class SigningKeyFixture: DeviceIdentitySigningKey, @unchecked Sendable {
    // Omits production root-helper IPC and System Keychain custody; preserves
    // real P-256 signing so fingerprint behavior remains authoritative.
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
    func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

private struct ConfigurationReaderFixture: BrewMDMEnrollmentConfigurationReading {
    // Omits production no-follow file metadata and strict-JSON checks. These
    // custody tests consume an already validated configuration value.
    let configuration: BrewMDMEnrollmentConfiguration
    init(_ configuration: BrewMDMEnrollmentConfiguration) { self.configuration = configuration }
    func read() throws -> BrewMDMEnrollmentConfiguration { configuration }
}

private struct FailingConfigurationReaderFixture: BrewMDMEnrollmentConfigurationReading {
    // Omits every production read rule and returns one fixed refusal.
    let error: any Error
    init(_ error: any Error) { self.error = error }
    func read() throws -> BrewMDMEnrollmentConfiguration { throw error }
}

private final class SequencedConfigurationReaderFixture: BrewMDMEnrollmentConfigurationReading {
    // Omits every production read rule. Each read returns the next fixed outcome and the
    // last one repeats, which is how a profile arriving between two reads looks.
    private let outcomes: Mutex<[Result<BrewMDMEnrollmentConfiguration, any Error>]>

    init(_ outcomes: [Result<BrewMDMEnrollmentConfiguration, any Error>]) {
        self.outcomes = Mutex(outcomes)
    }

    func read() throws -> BrewMDMEnrollmentConfiguration {
        try outcomes.withLock { outcomes in
            try (outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]).get()
        }
    }
}

private final class ChangingConfigurationReaderFixture: BrewMDMEnrollmentConfigurationReading,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var configurations: [BrewMDMEnrollmentConfiguration]

    init(_ configurations: [BrewMDMEnrollmentConfiguration]) {
        self.configurations = configurations
    }

    func read() throws -> BrewMDMEnrollmentConfiguration {
        try lock.withLock {
            guard !configurations.isEmpty else {
                throw BrewMDMEnrollmentConfigurationError.invalid
            }
            return configurations.removeFirst()
        }
    }
}

private struct KeyProviderFixture: DeviceIdentityKeyProvider {
    let key: any DeviceIdentitySigningKey
    init(_ key: any DeviceIdentitySigningKey) { self.key = key }
    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey { key }
}

private actor ConcurrentAcquisitionKeyProviderFixture: DeviceIdentityKeyProvider {
    private let key: any DeviceIdentitySigningKey
    private var loadCount = 0
    private var firstConcurrentWaiter: CheckedContinuation<Void, Never>?

    init(_ key: any DeviceIdentitySigningKey) {
        self.key = key
    }

    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey {
        loadCount += 1
        switch loadCount {
        case 1:
            return key
        case 2:
            await withCheckedContinuation { continuation in
                firstConcurrentWaiter = continuation
            }
        case 3:
            firstConcurrentWaiter?.resume()
            firstConcurrentWaiter = nil
        default:
            Issue.record("unexpected signing-key load outside the two-party acquisition")
        }
        return key
    }
}

private final class BindingStoreFixture: BrewMDMEnrollmentBindingStoring, @unchecked Sendable {
    // Omits the production store's descriptor safety, v4 signature verification,
    // durability, and replay refusal. Tests using it assert orchestration only;
    // frame refusal and immutable rebinding are covered against the real store.
    private let lock = NSLock()
    private var stored: BrewMDMEnrollmentBinding?

    init(_ binding: BrewMDMEnrollmentBinding? = nil) { stored = binding }

    var binding: BrewMDMEnrollmentBinding? {
        lock.withLock { stored }
    }

    func read(verifyingWith _: Data) throws -> BrewMDMEnrollmentBinding {
        try lock.withLock {
            guard let stored else { throw BrewMDMEnrollmentBindingError.absent }
            return stored
        }
    }

    func persist(
        _ binding: BrewMDMEnrollmentBinding,
        signature _: Data,
        verifyingWith _: Data
    ) throws {
        try lock.withLock {
            if let stored, stored != binding { throw BrewMDMEnrollmentBindingError.conflict }
            stored = binding
        }
    }
}

private final class AmbiguousBindingStoreFixture: BrewMDMEnrollmentBindingStoring,
    @unchecked Sendable
{
    // Omits production filesystem enforcement and models only an exact value
    // published before a durability error.
    private let lock = NSLock()
    private var stored: BrewMDMEnrollmentBinding?
    private var persists = 0

    var persistCount: Int { lock.withLock { persists } }

    func read(verifyingWith _: Data) throws -> BrewMDMEnrollmentBinding {
        try lock.withLock {
            guard let stored else { throw BrewMDMEnrollmentBindingError.absent }
            return stored
        }
    }

    func persist(
        _ binding: BrewMDMEnrollmentBinding,
        signature _: Data,
        verifyingWith _: Data
    ) throws {
        lock.withLock {
            persists += 1
            stored = binding
        }
        throw BrewMDMEnrollmentBindingError.persistence
    }
}

private final class AbsentThenSuccessfulBindingStoreFixture: BrewMDMEnrollmentBindingStoring,
    @unchecked Sendable
{
    // Omits production filesystem enforcement and models only a pre-publication
    // persistence failure followed by one successful create.
    private let lock = NSLock()
    private var stored: BrewMDMEnrollmentBinding?
    private var persists = 0

    var persistCount: Int { lock.withLock { persists } }

    func read(verifyingWith _: Data) throws -> BrewMDMEnrollmentBinding {
        try lock.withLock {
            guard let stored else { throw BrewMDMEnrollmentBindingError.absent }
            return stored
        }
    }

    func persist(
        _ binding: BrewMDMEnrollmentBinding,
        signature _: Data,
        verifyingWith _: Data
    ) throws {
        try lock.withLock {
            persists += 1
            if persists == 1 { throw BrewMDMEnrollmentBindingError.persistence }
            stored = binding
        }
    }
}

private final class FailedPersistenceReadbackFixture: BrewMDMEnrollmentBindingStoring,
    @unchecked Sendable
{
    // Omits production filesystem enforcement and exposes only the configured
    // post-failure read-back outcome.
    private let lock = NSLock()
    private let readback: Result<BrewMDMEnrollmentBinding, BrewMDMEnrollmentBindingError>
    private var persists = 0

    init(_ readback: Result<BrewMDMEnrollmentBinding, BrewMDMEnrollmentBindingError>) {
        self.readback = readback
    }

    var persistCount: Int { lock.withLock { persists } }

    func read(verifyingWith _: Data) throws -> BrewMDMEnrollmentBinding {
        try lock.withLock {
            guard persists > 0 else { throw BrewMDMEnrollmentBindingError.absent }
            return try readback.get()
        }
    }

    func persist(
        _ binding: BrewMDMEnrollmentBinding,
        signature _: Data,
        verifyingWith _: Data
    ) throws {
        lock.withLock { persists += 1 }
        throw BrewMDMEnrollmentBindingError.persistence
    }
}

private struct UnexpectedRetryError: Error {}

// Synthetic file and transport edge. Real file metadata and signed proof are
// covered independently by the handoff and transport fixtures.
private final class ManagedStarterFixture: BrewMDMEnrollmentStarting, BrewMDMPreauthorisationConsuming {
    let events = Mutex<[String]>([])
    let claimedNames = Mutex<[String]>([])
    let managed: PendingEnrollmentFixture?
    let interactive: PendingEnrollmentFixture
    private let material = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
    private let isStaged = Mutex(true)
    /// The failure for a token claim, if any, given the events up to and including that claim.
    private let claimFailure: @Sendable ([String]) -> EnrollmentTransportError?

    init(
        managed: PendingEnrollmentFixture?, interactive: PendingEnrollmentFixture,
        claimFailure: @escaping @Sendable ([String]) -> EnrollmentTransportError? = { _ in nil }
    ) {
        self.managed = managed
        self.interactive = interactive
        self.claimFailure = claimFailure
    }

    func consume() throws -> Data? { isStaged.withLock { $0 } ? material : nil }
    func remove(_ expected: Data) throws {
        #expect(expected == material)
        isStaged.withLock { $0 = false }
        events.withLock { $0.append("remove") }
    }

    func beginManaged(
        configuration: BrewMDMEnrollmentConfiguration, signingKey _: any DeviceIdentitySigningKey, token: Data
    ) async throws -> any BrewMDMPendingEnrollment {
        #expect(token == material)
        claimedNames.withLock { $0.append(configuration.proposedDeviceName) }
        let soFar = events.withLock { events in
            events.append("managed")
            return events
        }
        if let failure = claimFailure(soFar) { throw failure }
        guard let managed else { throw EnrollmentTransportError.tokenRefused }
        return managed
    }

    func begin(
        configuration _: BrewMDMEnrollmentConfiguration, signingKey _: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        events.withLock { $0.append("interactive") }
        return interactive
    }
}

private final class EnrollmentStarterFixture: BrewMDMEnrollmentStarting, @unchecked Sendable {
    // Omits production HTTPS, proposal-topology, decoder, and signing rules.
    // Completion values supplied here are treated as already verified.
    private let lock = NSLock()
    private var capabilities: [any BrewMDMPendingEnrollment]
    private var count = 0

    init(_ capabilities: [any BrewMDMPendingEnrollment]) { self.capabilities = capabilities }
    var beginCount: Int { lock.withLock { count } }

    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        try lock.withLock {
            count += 1
            guard !capabilities.isEmpty else { throw EnrollmentTransportError.terminal }
            return capabilities.removeFirst()
        }
    }
}

private struct FailingEnrollmentStarterFixture: BrewMDMEnrollmentStarting {
    // Omits all production start rules and returns one fixed bounded failure.
    let error: EnrollmentTransportError

    init(_ error: EnrollmentTransportError) {
        self.error = error
    }

    func begin(
        configuration _: BrewMDMEnrollmentConfiguration,
        signingKey _: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        throw error
    }
}

private final class PendingEnrollmentFixture: BrewMDMPendingEnrollment, @unchecked Sendable {
    // Omits production transport, decoder, topology, and signing enforcement;
    // it scripts already verified public-interface outcomes for custody tests.
    let presentation: EnrollmentPresentation
    private let lock = NSLock()
    private var preapprovalResults: [Result<Void, Error>]
    private var completions: [Result<EnrollmentResult, Error>]
    private var preapprovals = 0
    private var completionAttempts = 0

    init(
        locatorCode: String,
        preapprovalResults: [Result<Void, Error>] = [.success(())],
        completionResults: [Result<EnrollmentResult, Error>]
    ) throws {
        presentation = EnrollmentPresentation(
            verificationURI: URL(
                string: "https://brewmdm.uk/activate-device?code=\(locatorCode)"
            )!,
            locatorCode: locatorCode,
            expiresAt: 1_785_751_800
        )
        self.preapprovalResults = preapprovalResults
        completions = completionResults
    }

    var preapprovalCount: Int { lock.withLock { preapprovals } }
    var completionCount: Int { lock.withLock { completionAttempts } }

    func approvalPresentation() -> EnrollmentPresentation? { presentation }
    func approvalProvenance() -> EnrollmentApprovalProvenance { .interactive }

    func provePreapproval() async throws {
        try lock.withLock {
            preapprovals += 1
            guard !preapprovalResults.isEmpty else { return }
            return try preapprovalResults.removeFirst().get()
        }
    }

    func complete() async throws -> EnrollmentResult {
        try lock.withLock {
            completionAttempts += 1
            guard !completions.isEmpty else { throw EnrollmentTransportError.terminal }
            return try completions.removeFirst().get()
        }
    }
}

private final class SessionMinterFixture: BrewMDMDeviceSessionMinting, @unchecked Sendable {
    // Omits production HTTPS and device-authentication protocol enforcement.
    // These tests assert only custodian session orchestration.
    private let lock = NSLock()
    private var results: [Result<DeviceSessionCredential, Error>]
    private var count = 0

    init(credential: DeviceSessionCredential) { results = [.success(credential)] }
    init(results: [Result<DeviceSessionCredential, Error>]) { self.results = results }
    var callCount: Int { lock.withLock { count } }

    func mint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        try lock.withLock {
            count += 1
            guard !results.isEmpty else { throw EnrollmentTransportError.terminal }
            return try results.removeFirst().get()
        }
    }
}

private final class BlockingRemintFixture: BrewMDMDeviceSessionMinting, @unchecked Sendable {
    // Omits production HTTPS and authentication, retaining only concurrency
    // behavior needed to exercise the custodian's single-flight boundary.
    private struct State {
        var calls = 0
        var remintEntered = false
        var entryWaiters: [CheckedContinuation<Void, Never>] = []
        var releaseWaiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    var callCount: Int { state.withLock { $0.calls } }

    func mint(
        binding _: BrewMDMEnrollmentBinding,
        signingKey _: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        let ordinal = state.withLock { state in
            state.calls += 1
            return state.calls
        }
        switch ordinal {
        case 1:
            return try credential(0x55)
        case 2:
            await withCheckedContinuation { continuation in
                let entryWaiters = state.withLock { state in
                    state.remintEntered = true
                    state.releaseWaiter = continuation
                    let waiters = state.entryWaiters
                    state.entryWaiters.removeAll()
                    return waiters
                }
                entryWaiters.forEach { $0.resume() }
            }
            try Task.checkCancellation()
            return try credential(0x66)
        default:
            throw SessionMinterFixtureError.unavailable
        }
    }

    func waitUntilRemintEntered() async {
        await withCheckedContinuation { continuation in
            let entered = state.withLock { state in
                if !state.remintEntered {
                    state.entryWaiters.append(continuation)
                }
                return state.remintEntered
            }
            if entered { continuation.resume() }
        }
    }

    func releaseRemint() {
        state.withLock { state in
            let waiter = state.releaseWaiter
            state.releaseWaiter = nil
            return waiter
        }?.resume()
    }
}

private actor ExpiredSessionInventoryTransport: AgentHTTPTransport {
    private let rejected: DeviceSessionCredential
    private(set) var credentials: [DeviceSessionCredential] = []

    init(rejected: DeviceSessionCredential) {
        self.rejected = rejected
    }

    func challenge(body: Data) throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func session(body: Data, idempotencyKey: String) throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func inventory(
        body: Data,
        credential: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        credentials.append(credential)
        guard credential !== rejected else {
            return AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
        }
        return AgentHTTPResponse(
            statusCode: 200,
            retryAfter: nil,
            body: try sessionRepairInventoryReceipt()
        )
    }
}

private func sessionRepairInventorySnapshot() throws -> HomebrewInventorySnapshotV2 {
    let installed = HomebrewInventoryContentV1(
        hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
        sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
        formulae: [],
        casks: []
    )
    let content = HomebrewInventoryContentV2(
        hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
        installed: installed,
        outdated: .init(
            sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
            formulae: [],
            casks: []
        ),
        catalogueMetadata: []
    )
    return HomebrewInventorySnapshotV2(
        collectedAt: "2026-08-09T12:28:40.496Z",
        agentVersion: "0.3.13",
        endpointUpdateVariant: .test,
        sourceVersions: .init(homebrewVersion: "6.0.14", workbrewVersion: nil),
        content: content,
        contentHash: try HomebrewInventoryConformance.contentHash(for: content)
    )
}

private func sessionRepairInventoryReceipt() throws -> Data {
    try JSONSerialization.data(
        withJSONObject: [
            "status": "committed",
            "receipt": [
                "id": "123e4567-e89b-42d3-a456-426614174001",
                "collectedAt": "2026-08-09T12:28:40.496Z",
                "acceptedAt": "2026-08-09T12:33:28.217Z",
                "becameCurrent": true,
            ],
        ],
        options: [.sortedKeys]
    )
}

private enum SessionMinterFixtureError: Error {
    case unavailable
}

private final class StatusUpdaterFixture: BrewMDMDaemonStatusUpdating, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [BrewMDMDaemonStatusSnapshot] = []

    var snapshots: [BrewMDMDaemonStatusSnapshot] { lock.withLock { values } }
    func update(_ snapshot: BrewMDMDaemonStatusSnapshot) {
        lock.withLock { values.append(snapshot) }
    }
}
