import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("App observation host reads within one pass")
struct AppObservationPassReadTests {
    private static let issuedAt: UInt64 = 1_797_140_000

    @Test("scopes in one pass share host reads and their time, and the next pass reads again")
    func onePassReadsTheHostOnce() async throws {
        let transport = FixtureAppReportingTransport()
        let page = AgentHTTPResponse(
            statusCode: 200, retryAfter: nil, body: Self.scopePage(), contentType: "application/json",
            contentEncoding: nil, cacheControl: "no-store"
        )
        let accepted = AgentHTTPResponse(
            statusCode: 204, retryAfter: nil, body: Data(), contentType: nil,
            contentEncoding: nil, cacheControl: "no-store"
        )
        await transport.setScopeResponses([page, page])
        await transport.setPendingResponses(Array(repeating: accepted, count: 6))
        await transport.setPatcherResponses(Array(repeating: accepted, count: 6))

        let reads = HostReadCounter()
        let client = AppObservationReportClient(
            currentGeneration: {
                AppReportingEnrolmentGeneration(
                    origin: "https://reporting-device.example.test", instanceID: "fixture-instance",
                    deviceID: "fixture-device", keyID: "fixture-key", deviceAuthorityVersion: 1,
                    expectedPolicyKeyEpoch: 1
                )
            },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [
                try DeviceSessionCredential(bytes: Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes)),
            ]),
            transport: transport,
            pendingAppObserver: DarwinPendingAppRunningStateObserver(
                processRunner: reads,
                bundleIdentifierReader: { path, _ in reads.identifier(atBundlePath: path) }
            ),
            patcherProgressObserver: AppAutoPatchProgressCollector(stateReader: reads),
            signatureReader: reads,
            now: { Self.issuedAt + 100 + reads.tick() }
        )

        #expect(try await client.reportOnce().receiptsSubmitted == 6)
        // Three pending scopes over two running bundles, and three patcher scopes over two releases.
        #expect(reads.counts == HostReadCounter.Counts(samples: 1, bundles: 2, states: 2, signatures: 2))
        #expect(try await client.reportOnce().receiptsSubmitted == 6)
        #expect(reads.counts == HostReadCounter.Counts(samples: 2, bundles: 4, states: 4, signatures: 4))

        let receipts = try await transport.pendingPosts().map {
            try AppObservationReceiptsProtocolV1.decodePendingAppReceipt($0)
        }
        try #require(receipts.count == 6)
        for pass in [receipts[0 ..< 3], receipts[3 ..< 6]] {
            #expect(Set(pass.map(\.sampledAt)).count == 1)
            #expect(pass.allSatisfy { $0.evidence.observedAt == nil || $0.evidence.observedAt == $0.sampledAt })
            let statesByScope = Dictionary(uniqueKeysWithValues: pass.map { ($0.scopeId, $0.evidence.runningState) })
            #expect(statesByScope == [
                "10000000-0000-4000-8000-000000000001": .running,
                "10000000-0000-4000-8000-000000000002": .running,
                "10000000-0000-4000-8000-000000000003": .notRunning,
            ])
        }
        #expect(receipts[3].sampledAt > receipts[0].sampledAt)
    }

    private static func scopePage() -> Data {
        var scopes = ["b", "a", "absent"].enumerated().map { index, name in
            """
            {"scopeId":"10000000-0000-4000-8000-00000000000\(index + 1)",
            "itemId":"20000000-0000-4000-8000-00000000000\(index + 1)","kind":"pending-app",
            "bundleIdentifier":"example.invalid.\(name)","targetVersion":"1.2.0","issuedAt":\(issuedAt)}
            """
        }
        scopes += ["4.0.0-301", "4.0.0-301", "4.0.0-302"].enumerated().map { index, release in
            """
            {"scopeId":"10000000-0000-4000-8000-00000000000\(index + 4)",
            "itemId":"20000000-0000-4000-8000-00000000000\(index + 4)","kind":"patcher-progress",
            "bundleIdentifier":"example.invalid.patched","targetVersion":"2.3.0",
            "expectedPatcherRelease":"\(release)","patcherLabel":"title-\(index)","issuedAt":\(issuedAt)}
            """
        }
        return Data(#"{"protocolVersion":1,"scopes":[\#(scopes.joined(separator: ","))],"nextAfter":null}"#.utf8)
    }
}

private final class HostReadCounter: AppObservationProcessRunning, AppAutoPatchStateReading,
    InstalledAppSignatureReading {
    struct Counts: Equatable, Sendable {
        var samples = 0
        var bundles = 0
        var states = 0
        var signatures = 0
    }

    private let state = Mutex(Counts())
    private let clock = Mutex<UInt64>(0)

    /// A clock that moves on every reading.
    func tick() -> UInt64 {
        clock.withLock { value in
            value += 1
            return value
        }
    }

    var counts: Counts { state.withLock { $0 } }

    func executablePath(forPID _: Int32) -> String? { nil }

    func run(
        executablePath _: String, arguments _: [String], maximumBytes _: Int, timeout _: TimeInterval
    ) -> AppObservationProcessResult? {
        state.withLock { $0.samples += 1 }
        let rows = "101 /Applications/A.app/Contents/MacOS/A\n102 /Applications/B.app/Contents/MacOS/B"
        return AppObservationProcessResult(exitStatus: 0, stdout: Data(rows.utf8))
    }

    func identifier(atBundlePath path: String) -> AppBundleIdentifierLookup {
        state.withLock { $0.bundles += 1 }
        return .identifier(path.hasSuffix("/A.app") ? "example.invalid.a" : "example.invalid.b")
    }

    func installedSignatures(bundleIdentifiers _: Set<String>) -> [String: InstalledSignatureV2] {
        state.withLock { $0.signatures += 1 }
        return [:]
    }

    func read(expectedRelease _: String) -> AppAutoPatchLocalState {
        state.withLock { $0.states += 1 }
        return AppAutoPatchLocalState(installedApp: nil, compliance: nil, events: [])
    }
}
