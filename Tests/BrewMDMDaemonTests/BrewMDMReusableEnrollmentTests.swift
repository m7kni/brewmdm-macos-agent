import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
import BrewMDMProtocol
import BrewMDMReportingTransport
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon reusable managed enrolment")
struct BrewMDMReusableEnrollmentTests {
    enum Rejection: CaseIterable, Sendable {
        case refusal, unavailable, unlinkFailed
    }

    @Test("takes managed input before dispatch and never falls back or starts over", arguments: Rejection.allCases)
    func refusesOrExhaustsOnTheSameClaim(rejection: Rejection) async throws {
        let directory = URL(filePath: "/private/tmp").appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try #require(chown(directory.path, geteuid(), getegid()) == 0)
        try #require(chmod(directory.path, 0o700) == 0)

        let config = directory.appending(path: "enrollment.v1.json")
        try Data(
            #"{"origin":"https://control.example.test","proposedDeviceName":"Build Mac","proposedPlacement":null,"enrollmentMode":"reusable"}"#.utf8
        ).write(to: config)
        try #require(chown(config.path, geteuid(), getegid()) == 0)
        try #require(chmod(config.path, 0o644) == 0)
        let input = directory.appending(path: "reusable-enrollment-token.v1")
        try Data(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x61, count: DeviceAuthenticationV2Limits.credentialBytes)
        ).utf8).write(to: input)
        try #require(chown(input.path, geteuid(), getegid()) == 0)
        try #require(chmod(input.path, 0o600) == 0)

        let starter = RefusingManagedEnrollment(input: input, temporarilyUnavailable: rejection == .unavailable)
        let bindings = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        let key = ReusableEnrollmentKey()
        let status = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: DarwinBrewMDMEnrollmentConfigurationReader(
                testPath: config.path,
                expectedOwnerID: geteuid(), expectedGroupID: getegid(), expectedMode: 0o644
            ),
            keyProvider: key,
            enrollmentStarter: starter,
            reusableTokenConsumer: DarwinBrewMDMPreauthorisationConsumer(
                testPath: input.path,
                parentOwner: geteuid(), parentGroup: getegid(), parentMode: 0o700,
                fileOwner: geteuid(), fileGroup: getegid(),
                beforeCapabilityUnlink: {
                    if rejection == .unlinkFailed {
                        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
                    }
                }
            ),
            bindingStore: bindings,
            sessionMinter: UnexpectedReusableSessionMint(),
            statusUpdater: status,
            sleep: { _ in }
        )
        if rejection == .unlinkFailed {
            await #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
                try await custodian.establishSession()
            }
            #expect(FileManager.default.fileExists(atPath: input.path))
        } else {
            let failure: EnrollmentTransportError = rejection == .unavailable ? .retryable(.completion) : .terminal
            await #expect(throws: failure) { try await custodian.establishSession() }
            await #expect(throws: BrewMDMEnrollmentCustodyError.enrollmentFailed) {
                try await custodian.establishSession()
            }
            #expect(!FileManager.default.fileExists(atPath: input.path))
        }
        #expect(status.daemonStatus().state == .failedClosed)
        #expect(await !custodian.hasActiveSession())
        let publicKey = try await key.publicKeyX963()
        #expect(throws: BrewMDMEnrollmentBindingError.absent) {
            try bindings.read(verifyingWith: publicKey)
        }
        #expect(await starter.starts == (rejection == .unlinkFailed ? 0 : 1))
        let expectedCompletions: Int = switch rejection {
            case .refusal: 1
            case .unavailable: 3
            case .unlinkFailed: 0
        }
        #expect(await starter.completions == expectedCompletions)
    }
}

// The transport fixture models the outcomes after proof; the wire tests exercise
// the actual protocol decoder, signing and byte-identical replay separately.
private actor RefusingManagedEnrollment: BrewMDMEnrollmentStarting, BrewMDMPendingEnrollment {
    let input: URL
    let temporarilyUnavailable: Bool
    private(set) var starts = 0
    private(set) var completions = 0

    init(input: URL, temporarilyUnavailable: Bool) {
        self.input = input
        self.temporarilyUnavailable = temporarilyUnavailable
    }

    func begin(
        configuration _: BrewMDMEnrollmentConfiguration,
        signingKey _: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        Issue.record("unexpected legacy or interactive enrollment")
        throw CancellationError()
    }

    func releasePreauthorisedBindingAfterTerminal() async throws {
        Issue.record("unexpected legacy helper release")
    }

    func beginReusable(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey _: any DeviceIdentitySigningKey,
        token: Data
    ) async throws -> any BrewMDMPendingEnrollment {
        starts += 1
        #expect(configuration.usesReusableToken)
        #expect(!FileManager.default.fileExists(atPath: input.path))
        let matches = token == Data(repeating: 0x61, count: DeviceAuthenticationV2Limits.credentialBytes)
        #expect(matches)
        return self
    }

    func provePreapproval() async throws {}

    func complete() async throws -> EnrollmentResult {
        completions += 1
        throw temporarilyUnavailable ? EnrollmentTransportError.retryable(.completion) : .terminal
    }
}

private struct ReusableEnrollmentKey: DeviceIdentitySigningKey, DeviceIdentityKeyProvider {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()

    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey { self }
    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
    func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

private struct UnexpectedReusableSessionMint: BrewMDMDeviceSessionMinting {
    func mint(
        binding _: BrewMDMEnrollmentBinding,
        signingKey _: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        Issue.record("unexpected session mint")
        throw CancellationError()
    }
}
