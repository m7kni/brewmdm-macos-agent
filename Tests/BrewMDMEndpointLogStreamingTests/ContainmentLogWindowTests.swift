import BrewMDMDeviceIdentity
@testable import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import OSLog
import Testing

@Test("only confirmed inactive streaming is diagnostic rather than a loss error")
func containmentMarkerSeverity() {
    #expect(ContainmentEndpointLogBuffer.markerLevel(reason: "stream-inactive") == .debug)
    #expect(ContainmentEndpointLogBuffer.markerLevel(reason: "unconfirmed") == .error)
    #expect(ContainmentEndpointLogBuffer.markerLevel(reason: "buffer-discard") == .error)
}

@Test("an enabled containment stream commits both observation windows before exit")
func containmentTerminalSurvivesExit() async throws {
    let fixture = try await ContainmentRecorderFixture()
    let outbox = fixture.outbox
    let location = fixture.location
    defer { try? FileManager.default.removeItem(at: location.deletingLastPathComponent()) }
    let observations = LockedContainmentClock([1, 250_000_002])
    let fallback = CapturingFallbackLossMarker()
    let buffer = ContainmentEndpointLogBuffer(
        base: BrewMDMDiscardingEndpointLogger(),
        recorder: nil,
        recorderFactory: {
            try EndpointLogStreamOutbox.makeRecorder(
                location: location, now: { 2 }, unixNanoseconds: { 250_000_002 }
            )
        },
        retryPolicy: .controlled(maximumAttempts: 3, wallClockBudget: .seconds(5), attemptTimeout: .seconds(1)),
        unixNanoseconds: { observations.next() },
        fallbackLossMarker: { fallback.record($0) }
    )
    buffer.record(.init(component: .containment, event: .containmentStarted))
    buffer.record(.init(component: .containment, event: .containmentTerminal, disposition: .failed))
    await buffer.flush()

    #expect(fallback.markers.isEmpty)
    #expect(try await outbox.containmentDiscardMarkers().isEmpty)
    let reopened = try EndpointLogStreamOutbox(location: location, signingKey: ContainmentTestKey())
    let batch = try #require(await reopened.pendingBatch(now: 2))
    #expect(batch.firstSequence == 1)
    #expect(batch.lastSequence == 2)
    #expect(batch.lossIntervals.isEmpty)
}

struct ContainmentRecorderFixture {
    let outbox: EndpointLogStreamOutbox
    let recorder: any EndpointLogStreamRecording
    let location: URL

    init() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: S_IRWXU]
        )
        let location = directory.appendingPathComponent("outbox.json")
        let outbox = try EndpointLogStreamOutbox(location: location, signingKey: ContainmentTestKey())
        try await outbox.apply(
            configuration: .init(
                state: .enabled,
                issuedAt: 1,
                expiresAt: 1_000,
                retentionClass: .diagnostic
            ),
            now: 1
        )
        self.outbox = outbox
        self.location = location
        recorder = await outbox.makeRecorder(now: { 1 }, unixNanoseconds: { 1 })
    }
}

final class ContainmentTestKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()
    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }
    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

final class CapturingFallbackLossMarker: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [ContainmentEndpointLogDiscardMarker] = []

    var markers: [ContainmentEndpointLogDiscardMarker] { lock.withLock { captured } }

    func record(_ marker: ContainmentEndpointLogDiscardMarker) {
        lock.withLock { captured.append(marker) }
    }
}

final class LockedContainmentClock: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64]

    init(_ values: [UInt64]) { self.values = values }

    func next() -> UInt64 {
        lock.withLock {
            precondition(!values.isEmpty)
            return values.removeFirst()
        }
    }
}
