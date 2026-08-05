import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Foundation

package enum BrewMDMEnrollmentCustodyError: Error, Equatable, Sendable {
    case concurrentRun
    case bindingConflict
    case keyUnavailable
    case enrollmentFailed
    case sessionUnavailable
}

package protocol BrewMDMPendingEnrollment: Sendable {
    var presentation: EnrollmentPresentation { get }
    func provePreapproval() async throws
    func complete() async throws -> EnrollmentResult
}

extension PendingEnrollmentCapability: BrewMDMPendingEnrollment {}

package protocol BrewMDMEnrollmentStarting: Sendable {
    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment
}

package struct ProductionBrewMDMEnrollmentStarter: BrewMDMEnrollmentStarting {
    package init() {}

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        let client = InteractiveDeviceEnrollmentClient(
            origin: configuration.origin,
            signingKey: signingKey,
            unixSeconds: {
                let seconds = Date().timeIntervalSince1970
                return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
            },
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
        return try await client.begin(
            proposedDeviceName: configuration.proposedDeviceName,
            proposedPlacement: configuration.proposedPlacement
        )
    }
}

package protocol BrewMDMDeviceSessionMinting: Sendable {
    func mint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential
}

package struct ProductionBrewMDMDeviceSessionMinter: BrewMDMDeviceSessionMinting {
    package init() {}

    package func mint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        guard let origin = URL(string: binding.origin), origin.absoluteString == binding.origin else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
        let client = DeviceSessionClient(
            instanceId: binding.instanceID,
            deviceId: binding.deviceID,
            keyId: binding.keyID,
            proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
            transport: transport,
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
        return try await client.acquireSession()
    }
}

package protocol BrewMDMDaemonStatusUpdating: Sendable {
    func update(_ snapshot: BrewMDMDaemonStatusSnapshot)
}

package final class BrewMDMDaemonStatusStore: BrewMDMDaemonStatusUpdating,
    BrewMDMDaemonStatusProviding, @unchecked Sendable
{
    private let lock = NSLock()
    private var snapshot = BrewMDMDaemonStatusSnapshot(state: .starting)

    package init() {}

    package func update(_ snapshot: BrewMDMDaemonStatusSnapshot) {
        lock.withLock { self.snapshot = snapshot }
    }

    package func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        lock.withLock { snapshot }
    }
}

package actor BrewMDMEnrollmentCustodian: DeviceSessionAcquiring {
    private enum RunState {
        case idle
        case running
        case established
    }

    private let configurationReader: any BrewMDMEnrollmentConfigurationReading
    private let keyProvider: any DeviceIdentityKeyProvider
    private let enrollmentStarter: any BrewMDMEnrollmentStarting
    private let bindingStore: any BrewMDMEnrollmentBindingStoring
    private let sessionMinter: any BrewMDMDeviceSessionMinting
    private let statusUpdater: any BrewMDMDaemonStatusUpdating
    private let sleep: @Sendable (UInt64) async throws -> Void
    private var runState = RunState.idle
    private var activeSession: DeviceSessionCredential?

    package init(
        configurationReader: any BrewMDMEnrollmentConfigurationReading,
        keyProvider: any DeviceIdentityKeyProvider,
        enrollmentStarter: any BrewMDMEnrollmentStarting,
        bindingStore: any BrewMDMEnrollmentBindingStoring,
        sessionMinter: any BrewMDMDeviceSessionMinting,
        statusUpdater: any BrewMDMDaemonStatusUpdating,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.configurationReader = configurationReader
        self.keyProvider = keyProvider
        self.enrollmentStarter = enrollmentStarter
        self.bindingStore = bindingStore
        self.sessionMinter = sessionMinter
        self.statusUpdater = statusUpdater
        self.sleep = sleep
    }

    package func establishSession() async throws {
        guard runState == .idle else { throw BrewMDMEnrollmentCustodyError.concurrentRun }
        runState = .running
        do {
            let configuration = try configurationReader.read()
            let signingKey: any DeviceIdentitySigningKey
            do {
                signingKey = try await keyProvider.loadOrCreateSigningKey()
            } catch {
                throw BrewMDMEnrollmentCustodyError.keyUnavailable
            }
            let fingerprint = try await Self.fingerprint(signingKey)

            do {
                let binding = try bindingStore.read()
                guard binding.origin == configuration.origin.url.absoluteString,
                      binding.keyFingerprint == fingerprint
                else {
                    throw BrewMDMEnrollmentCustodyError.bindingConflict
                }
                activeSession = try await mintSession(
                    binding: binding,
                    signingKey: signingKey
                )
                runState = .established
                statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
                return
            } catch BrewMDMEnrollmentBindingError.absent {
                // The daemon owns a new memory-only interactive claim below.
            }

            try await enroll(
                configuration: configuration,
                signingKey: signingKey,
                fingerprint: fingerprint
            )
            runState = .established
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        } catch is CancellationError {
            runState = .idle
            throw CancellationError()
        } catch {
            runState = .idle
            activeSession = nil
            statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .failedClosed))
            throw error
        }
    }

    package func hasActiveSession() -> Bool {
        activeSession != nil
    }

    package func releaseEstablishedSession() {
        activeSession = nil
    }

    package func reportingOrigin() async throws -> URL {
        guard runState == .established else {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
        do {
            let configuration = try configurationReader.read()
            let signingKey = try await keyProvider.loadOrCreateSigningKey()
            let binding = try bindingStore.read()
            guard binding.origin == configuration.origin.url.absoluteString,
                  binding.keyFingerprint == (try await Self.fingerprint(signingKey))
            else {
                throw BrewMDMEnrollmentCustodyError.bindingConflict
            }
            return configuration.origin.url
        } catch BrewMDMEnrollmentCustodyError.bindingConflict {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.absent {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.corrupt {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.unsafeRecord {
            throw DeviceSessionAcquisitionError.terminal
        } catch {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
    }

    package func acquireSession() async throws -> DeviceSessionCredential {
        guard runState == .established else {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
        do {
            let configuration = try configurationReader.read()
            let signingKey = try await keyProvider.loadOrCreateSigningKey()
            let binding = try bindingStore.read()
            guard binding.origin == configuration.origin.url.absoluteString,
                  binding.keyFingerprint == (try await Self.fingerprint(signingKey))
            else {
                throw BrewMDMEnrollmentCustodyError.bindingConflict
            }
            if let session = activeSession {
                return session
            }
            let session = try await sessionMinter.mint(
                binding: binding,
                signingKey: signingKey
            )
            return session
        } catch is CancellationError {
            throw DeviceSessionAcquisitionError.cancelled
        } catch BrewMDMEnrollmentCustodyError.bindingConflict {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.absent {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.corrupt {
            throw DeviceSessionAcquisitionError.terminal
        } catch BrewMDMEnrollmentBindingError.unsafeRecord {
            throw DeviceSessionAcquisitionError.terminal
        } catch {
            throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
        }
    }

    private func enroll(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        fingerprint: Data
    ) async throws {
        var hasPresentedLocator = false
        while true {
            try Task.checkCancellation()
            let pending: any BrewMDMPendingEnrollment
            do {
                pending = try await enrollmentStarter.begin(
                    configuration: configuration,
                    signingKey: signingKey
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await pollDelay()
                continue
            }

            statusUpdater.update(try BrewMDMDaemonStatusSnapshot.awaitingApproval(
                verificationURI: pending.presentation.verificationURI.absoluteString,
                locatorCode: pending.presentation.locatorCode,
                expiresAt: pending.presentation.expiresAt,
                locatorRotated: hasPresentedLocator
            ))
            hasPresentedLocator = true

            guard try await provePreapproval(pending) else {
                try await pollDelay()
                continue
            }

            while true {
                let result: EnrollmentResult
                do {
                    result = try await pending.complete()
                } catch EnrollmentTransportError.retryable(.completion) {
                    try await pollDelay()
                    continue
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try await pollDelay()
                    break
                }

                let binding = try BrewMDMEnrollmentBinding(
                    origin: configuration.origin.url.absoluteString,
                    instanceID: result.receipt.instanceId,
                    deviceID: result.receipt.deviceId,
                    keyID: result.receipt.keyId,
                    keyFingerprint: fingerprint,
                    deviceAuthorityVersion: result.receipt.deviceAuthorityVersion,
                    expectedPolicyKeyEpoch: result.receipt.expectedPolicyKeyEpoch
                )
                try await persistBinding(binding)
                if let session = result.sessionCredential {
                    activeSession = session
                } else {
                    statusUpdater.update(BrewMDMDaemonStatusSnapshot(state: .starting))
                    activeSession = try await mintSession(
                        binding: binding,
                        signingKey: signingKey
                    )
                }
                return
            }
        }
    }

    private func persistBinding(_ binding: BrewMDMEnrollmentBinding) async throws {
        while true {
            do {
                try bindingStore.persist(binding)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                do {
                    let published = try bindingStore.read()
                    guard published == binding else {
                        throw BrewMDMEnrollmentBindingError.conflict
                    }
                    return
                } catch BrewMDMEnrollmentBindingError.absent {
                    try await pollDelay()
                }
            }
        }
    }

    private func provePreapproval(_ pending: any BrewMDMPendingEnrollment) async throws -> Bool {
        while true {
            do {
                try await pending.provePreapproval()
                return true
            } catch EnrollmentTransportError.retryable(.preapproval) {
                try await pollDelay()
            } catch EnrollmentTransportError.preapprovalOutcomeUnknown {
                return true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return false
            }
        }
    }

    private func pollDelay() async throws {
        try await sleep(UInt64(
            DeviceAuthenticationV2Limits.interactiveClaimApprovalPollIntervalSeconds
        ))
    }

    private func mintSession(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        while true {
            do {
                return try await sessionMinter.mint(
                    binding: binding,
                    signingKey: signingKey
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await pollDelay()
            }
        }
    }

    private static func fingerprint(
        _ signingKey: any DeviceIdentitySigningKey
    ) async throws -> Data {
        let publicKey = try await signingKey.publicKeyX963()
        guard publicKey.count == DeviceAuthenticationV2Limits.publicKeyBytes,
              publicKey.first == 0x04,
              (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil
        else {
            throw BrewMDMEnrollmentCustodyError.keyUnavailable
        }
        return Data(SHA256.hash(data: publicKey))
    }
}
