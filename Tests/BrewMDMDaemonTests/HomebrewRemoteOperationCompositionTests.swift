import BrewMDMDeviceIdentity
import BrewMDMEndpointUpdate
import BrewMDMInventoryCollector
import BrewMDMLogging
import BrewMDMMacOSProcess
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon

struct HomebrewRemoteOperationCompositionTests {
    @Test("stable-state signature changes for formula install and removal")
    func stableStateSignatureTracksFormulaInstallAndRemoval() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cellar = prefix.appendingPathComponent("Cellar", isDirectory: true)
        try FileManager.default.createDirectory(
            at: cellar,
            withIntermediateDirectories: true
        )
        let scanner = HomebrewInventoryStableStateScanner(testPrefix: prefix)
        let baseline = try scanner.signature()

        try FileManager.default.createDirectory(
            at: cellar
                .appendingPathComponent("hello", isDirectory: true)
                .appendingPathComponent("2.12.3", isDirectory: true),
            withIntermediateDirectories: true
        )
        let installed = try scanner.signature()

        try FileManager.default.removeItem(
            at: cellar.appendingPathComponent("hello", isDirectory: true)
        )
        let removed = try scanner.signature()

        #expect(installed != baseline)
        #expect(removed == baseline)
    }

    @Test("stable-state scan rejects package counts beyond the generated boundary")
    func stableStateSignatureRejectsPackageOverflow() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cellar = prefix.appendingPathComponent("Cellar", isDirectory: true)
        for packageName in ["one", "two"] {
            try FileManager.default.createDirectory(
                at: cellar.appendingPathComponent(packageName, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let scanner = HomebrewInventoryStableStateScanner(
            testPrefix: prefix,
            limits: .init(
                maximumPackages: 1,
                maximumVersionsPerPackage: 1,
                maximumVersions: 1,
                maximumStringUTF8Bytes: 8
            )
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.limitExceeded) {
            try scanner.signature()
        }
    }

    @Test("stable-state scan rejects version counts beyond the per-package boundary")
    func stableStateSignatureRejectsPerPackageVersionOverflow() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let package = prefix
            .appendingPathComponent("Cellar", isDirectory: true)
            .appendingPathComponent("hello", isDirectory: true)
        for version in ["1.0", "2.0"] {
            try FileManager.default.createDirectory(
                at: package.appendingPathComponent(version, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let scanner = HomebrewInventoryStableStateScanner(
            testPrefix: prefix,
            limits: .init(
                maximumPackages: 2,
                maximumVersionsPerPackage: 1,
                maximumVersions: 2,
                maximumStringUTF8Bytes: 8
            )
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.limitExceeded) {
            try scanner.signature()
        }
    }

    @Test("stable-state cask scan charges ignored metadata against version bounds")
    func stableStateSignatureChargesCaskMetadataAgainstVersionBounds() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cask = prefix
            .appendingPathComponent("Caskroom", isDirectory: true)
            .appendingPathComponent("example-app", isDirectory: true)
        for entry in [".metadata", "4.5.6"] {
            try FileManager.default.createDirectory(
                at: cask.appendingPathComponent(entry, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let scanner = HomebrewInventoryStableStateScanner(
            testPrefix: prefix,
            limits: .init(
                maximumPackages: 1,
                maximumVersionsPerPackage: 1,
                maximumVersions: 1,
                maximumStringUTF8Bytes: 16
            )
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.limitExceeded) {
            try scanner.signature()
        }
    }

    @Test("stable-state scan rejects aggregate version counts beyond the generated boundary")
    func stableStateSignatureRejectsAggregateVersionOverflow() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cellar = prefix.appendingPathComponent("Cellar", isDirectory: true)
        for packageName in ["one", "two"] {
            try FileManager.default.createDirectory(
                at: cellar
                    .appendingPathComponent(packageName, isDirectory: true)
                    .appendingPathComponent("1.0", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        let scanner = HomebrewInventoryStableStateScanner(
            testPrefix: prefix,
            limits: .init(
                maximumPackages: 2,
                maximumVersionsPerPackage: 2,
                maximumVersions: 1,
                maximumStringUTF8Bytes: 8
            )
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.limitExceeded) {
            try scanner.signature()
        }
    }

    @Test("stable-state scan rejects names beyond the generated string boundary")
    func stableStateSignatureRejectsStringOverflow() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        try FileManager.default.createDirectory(
            at: prefix
                .appendingPathComponent("Cellar", isDirectory: true)
                .appendingPathComponent("too-long", isDirectory: true),
            withIntermediateDirectories: true
        )
        let scanner = HomebrewInventoryStableStateScanner(
            testPrefix: prefix,
            limits: .init(
                maximumPackages: 1,
                maximumVersionsPerPackage: 1,
                maximumVersions: 1,
                maximumStringUTF8Bytes: 3
            )
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.limitExceeded) {
            try scanner.signature()
        }
    }

    @Test("stable-state scan bounds non-package directory noise")
    func stableStateSignatureRejectsExcessDirectoryNoise() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cellar = prefix.appendingPathComponent("Cellar", isDirectory: true)
        try FileManager.default.createDirectory(at: cellar, withIntermediateDirectories: true)
        for fileName in ["one", "two"] {
            try Data().write(to: cellar.appendingPathComponent(fileName))
        }
        let scanner = HomebrewInventoryStableStateScanner(
            testPrefix: prefix,
            limits: .init(
                maximumPackages: 1,
                maximumVersionsPerPackage: 1,
                maximumVersions: 1,
                maximumStringUTF8Bytes: 8
            )
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.limitExceeded) {
            try scanner.signature()
        }
    }

    @Test("stable-state scan applies the aggregate version budget across packages")
    func stableStateSignatureChargesAggregateVersionNoise() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cellar = prefix.appendingPathComponent("Cellar", isDirectory: true)
        for packageName in ["one", "two"] {
            let package = cellar.appendingPathComponent(packageName, isDirectory: true)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try Data().write(to: package.appendingPathComponent("noise"))
        }
        let scanner = HomebrewInventoryStableStateScanner(
            testPrefix: prefix,
            limits: .init(
                maximumPackages: 2,
                maximumVersionsPerPackage: 1,
                maximumVersions: 1,
                maximumStringUTF8Bytes: 8
            )
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.limitExceeded) {
            try scanner.signature()
        }
    }

    @Test("stable-state signature distinguishes packages from versions")
    func stableStateSignatureFramesEntryKinds() throws {
        let firstPrefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let secondPrefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: firstPrefix)
            try? FileManager.default.removeItem(at: secondPrefix)
        }
        try FileManager.default.createDirectory(
            at: firstPrefix
                .appendingPathComponent("Cellar", isDirectory: true)
                .appendingPathComponent("one", isDirectory: true)
                .appendingPathComponent("two", isDirectory: true),
            withIntermediateDirectories: true
        )
        for packageName in ["one", "two"] {
            try FileManager.default.createDirectory(
                at: secondPrefix
                    .appendingPathComponent("Cellar", isDirectory: true)
                    .appendingPathComponent(packageName, isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        #expect(
            try HomebrewInventoryStableStateScanner(testPrefix: firstPrefix).signature()
                != HomebrewInventoryStableStateScanner(testPrefix: secondPrefix).signature()
        )
    }

    @Test("stable-state signature changes when an installed version changes")
    func stableStateSignatureTracksVersionChanges() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let package = prefix
            .appendingPathComponent("Cellar", isDirectory: true)
            .appendingPathComponent("hello", isDirectory: true)
        try FileManager.default.createDirectory(
            at: package.appendingPathComponent("1.0", isDirectory: true),
            withIntermediateDirectories: true
        )
        let scanner = HomebrewInventoryStableStateScanner(testPrefix: prefix)
        let first = try scanner.signature()

        try FileManager.default.removeItem(at: package.appendingPathComponent("1.0"))
        try FileManager.default.createDirectory(
            at: package.appendingPathComponent("2.0", isDirectory: true),
            withIntermediateDirectories: true
        )

        #expect(try scanner.signature() != first)
    }

    @Test("filesystem and uploaded inventory use the same stable-state signature")
    func filesystemAndUploadedInventorySignaturesMatch() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: prefix) }
        for version in ["2.12.3", "2.13.0"] {
            try FileManager.default.createDirectory(
                at: prefix
                    .appendingPathComponent("Cellar", isDirectory: true)
                    .appendingPathComponent("hello", isDirectory: true)
                    .appendingPathComponent(version, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        try FileManager.default.createDirectory(
            at: prefix
                .appendingPathComponent("Caskroom", isDirectory: true)
                .appendingPathComponent("example-app", isDirectory: true)
                .appendingPathComponent("4.5.6", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: prefix
                .appendingPathComponent("Caskroom", isDirectory: true)
                .appendingPathComponent("example-app", isDirectory: true)
                .appendingPathComponent(".metadata", isDirectory: true),
            withIntermediateDirectories: true
        )
        let installed = HomebrewInventoryContentV1(
            hashRevision: "test",
            sourceFormat: "test",
            formulae: [HomebrewInventoryFormulaV1(
                identity: .init(kind: .formula, tap: "homebrew/core", token: "hello"),
                installed: [
                    .init(version: "2.12.3", installedOnRequest: true),
                    .init(version: "2.13.0", installedOnRequest: false),
                ],
                linkedVersion: "2.13.0",
                kegOnly: false,
                pinned: false,
                outdated: false
            )],
            casks: [HomebrewInventoryCaskV1(
                identity: .init(kind: .cask, tap: "homebrew/cask", token: "example-app"),
                installedVersion: "4.5.6",
                pinned: false,
                pinnedVersion: nil,
                autoUpdates: false,
                outdated: false
            )]
        )

        let scanner = HomebrewInventoryStableStateScanner(testPrefix: prefix)
        let reportedSignature = HomebrewInventoryStableStateScanner.signature(for: installed)

        #expect(try scanner.signature() == reportedSignature)
        #expect(try scanner.signature() == reportedSignature)
    }

    @Test("stable-state signature is independent of directory creation order")
    func stableStateSignatureIsCanonical() throws {
        let prefixes = (0 ..< 2).map { _ in
            FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
        }
        defer { prefixes.forEach { try? FileManager.default.removeItem(at: $0) } }
        for (prefix, packageNames) in zip(prefixes, [["alpha", "beta"], ["beta", "alpha"]]) {
            for packageName in packageNames {
                try FileManager.default.createDirectory(
                    at: prefix
                        .appendingPathComponent("Cellar", isDirectory: true)
                        .appendingPathComponent(packageName, isDirectory: true)
                        .appendingPathComponent("1.0", isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
        }

        #expect(
            try HomebrewInventoryStableStateScanner(testPrefix: prefixes[0]).signature()
                == HomebrewInventoryStableStateScanner(testPrefix: prefixes[1]).signature()
        )
    }

    @Test("stable-state scan does not follow package symlinks")
    func stableStateSignatureIgnoresSymlinks() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: prefix)
            try? FileManager.default.removeItem(at: external)
        }
        let cellar = prefix.appendingPathComponent("Cellar", isDirectory: true)
        try FileManager.default.createDirectory(at: cellar, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: external.appendingPathComponent("1.0", isDirectory: true),
            withIntermediateDirectories: true
        )
        let scanner = HomebrewInventoryStableStateScanner(testPrefix: prefix)
        let baseline = try scanner.signature()

        try FileManager.default.createSymbolicLink(
            at: cellar.appendingPathComponent("linked", isDirectory: true),
            withDestinationURL: external
        )

        #expect(try scanner.signature() == baseline)
    }

    @Test("stable-state scan does not follow a symlinked Homebrew root")
    func stableStateSignatureIgnoresSymlinkedRoot() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: prefix)
            try? FileManager.default.removeItem(at: external)
        }
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: external
                .appendingPathComponent("hello", isDirectory: true)
                .appendingPathComponent("1.0", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: prefix.appendingPathComponent("Cellar", isDirectory: true),
            withDestinationURL: external
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.unavailable) {
            try HomebrewInventoryStableStateScanner(testPrefix: prefix).signature()
        }
    }

    @Test("stable-state scan fails closed for a symlinked Homebrew prefix")
    func stableStateSignatureRejectsSymlinkedPrefix() throws {
        let prefix = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let external = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: prefix)
            try? FileManager.default.removeItem(at: external)
        }
        try FileManager.default.createDirectory(
            at: external
                .appendingPathComponent("Cellar", isDirectory: true)
                .appendingPathComponent("hello", isDirectory: true)
                .appendingPathComponent("1.0", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: prefix,
            withDestinationURL: external
        )

        #expect(throws: HomebrewInventoryStableStateScannerError.unavailable) {
            try HomebrewInventoryStableStateScanner(testPrefix: prefix).signature()
        }
    }

    @Test("WebSocket success does not invoke long-poll")
    func webSocketOfferIsPrimary() async throws {
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 7, count: 32))
        let probe = OfferReceptionProbe(webSocketResult: .success(Data("offer".utf8)))
        let receiver = HomebrewOperationOfferReceiver(
            webSocketOffer: { try await probe.webSocket($0) },
            longPollOffer: { try await probe.longPoll($0) }
        )

        let reception = try await receiver.receive(credential: credential)

        #expect(reception == HomebrewOperationOfferReception(
            bytes: Data("offer".utf8), transport: .webSocket
        ))
        #expect(await probe.webSocketCredential === credential)
        #expect(await probe.longPollCredential == nil)
    }

    @Test("connection failure falls back once with the same credential object")
    func unavailableWebSocketFallsBackWithSameCredential() async throws {
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))
        let probe = OfferReceptionProbe(
            webSocketResult: .failure(AgentHTTPTransportError.transportFailed),
            longPollResult: .success(Data("fallback".utf8))
        )
        let receiver = HomebrewOperationOfferReceiver(
            webSocketOffer: { try await probe.webSocket($0) },
            longPollOffer: { try await probe.longPoll($0) }
        )

        let reception = try await receiver.receive(credential: credential)

        #expect(reception == HomebrewOperationOfferReception(
            bytes: Data("fallback".utf8), transport: .longPoll
        ))
        #expect(await probe.webSocketCredential === credential)
        #expect(await probe.longPollCredential === credential)
    }

    @Test("stream unauthorized remints once then preserves WebSocket-to-long-poll fallback")
    func streamUnauthorizedRemintsBeforeTransportFallback() async throws {
        let rejected = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))
        let replacement = try DeviceSessionCredential(bytes: Data(repeating: 9, count: 32))
        let sessions = OperationSessionRepairFixture(
            rejected: rejected,
            replacement: replacement
        )
        let probe = SessionRepairOfferProbe(
            rejected: rejected,
            replacement: replacement
        )
        let receiver = HomebrewOperationOfferReceiver(
            webSocketOffer: { try await probe.webSocket($0) },
            longPollOffer: { await probe.longPoll($0) }
        )

        let reception = try await BrewMDMAuthenticatedDeviceRequest(
            sessionAcquirer: sessions
        ).perform { credential in
            try await receiver.receive(credential: credential)
        }

        #expect(reception == HomebrewOperationOfferReception(
            bytes: Data("fallback".utf8), transport: .longPoll
        ))
        #expect(await sessions.acquisitionCount == 2)
        #expect(await sessions.invalidationCount == 1)
        let webSocketCredentials = await probe.webSocketCredentials
        #expect(webSocketCredentials.count == 2)
        #expect(webSocketCredentials[0] === rejected)
        #expect(webSocketCredentials[1] === replacement)
        #expect(await probe.longPollCredential === replacement)
    }

    @Test("a second stream unauthorized clears authority without a third mint")
    func repeatedStreamUnauthorizedIsBounded() async throws {
        let rejected = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))
        let replacement = try DeviceSessionCredential(bytes: Data(repeating: 9, count: 32))
        let sessions = OperationSessionRepairFixture(
            rejected: rejected,
            replacement: replacement
        )
        let requests = Mutex(0)

        await #expect(throws: AgentOperationAuthenticationError.unauthorized) {
            _ = try await BrewMDMAuthenticatedDeviceRequest(
                sessionAcquirer: sessions
            ).perform { _ -> Data in
                requests.withLock { $0 += 1 }
                throw AgentOperationAuthenticationError.unauthorized
            }
        }

        #expect(requests.withLock { $0 } == 2)
        #expect(await sessions.acquisitionCount == 2)
        #expect(await sessions.invalidationCount == 2)
    }

    @Test("endpoint update unauthorized remints the shared device session")
    func endpointUpdateUnauthorizedRemintsSharedSession() async throws {
        let rejected = try DeviceSessionCredential(bytes: Data(repeating: 8, count: 32))
        let replacement = try DeviceSessionCredential(bytes: Data(repeating: 9, count: 32))
        let sessions = OperationSessionRepairFixture(
            rejected: rejected,
            replacement: replacement
        )

        let result = try await BrewMDMAuthenticatedDeviceRequest(
            sessionAcquirer: sessions
        ).perform { credential in
            guard credential === replacement else {
                throw EndpointUpdateAuthenticationError.unauthorized
            }
            return true
        }

        #expect(result)
        #expect(await sessions.acquisitionCount == 2)
        #expect(await sessions.invalidationCount == 1)
    }

    @Test(
        "invalid frames, authorization responses, bounds failures, and cancellation do not fall back",
        arguments: [
            AgentHTTPTransportError.invalidResponse,
            AgentHTTPTransportError.responseTooLarge,
            AgentHTTPTransportError.cancelled,
        ]
    )
    func failClosedWebSocketErrorsDoNotFallBack(
        error: AgentHTTPTransportError
    ) async throws {
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 9, count: 32))
        let probe = OfferReceptionProbe(webSocketResult: .failure(error))
        let receiver = HomebrewOperationOfferReceiver(
            webSocketOffer: { try await probe.webSocket($0) },
            longPollOffer: { try await probe.longPoll($0) }
        )

        await #expect(throws: error) {
            _ = try await receiver.receive(credential: credential)
        }
        #expect(await probe.longPollCredential == nil)
    }

    @Test("a succeeded result receipt queues exactly one inventory publication")
    func succeededReceiptQueuesOnePublication() async throws {
        let probe = PublicationProbe()
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()

        await trigger.resultAccepted(request: result, receipt: try resultReceipt(for: result))

        #expect(await eventually { await probe.reportCount == 1 })
    }

    @Test("failed, malformed, and mismatched result receipts do not publish inventory")
    func nonSucceededOrUnassociatedReceiptsDoNotPublish() async throws {
        let probe = PublicationProbe()
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()

        await trigger.resultAccepted(
            request: result,
            receipt: try resultReceipt(for: result, targetState: "failed")
        )
        await trigger.resultAccepted(request: Data("{}".utf8), receipt: Data("{}".utf8))
        await trigger.resultAccepted(
            request: result,
            receipt: try resultReceipt(
                for: result,
                operationID: "99999999-0000-4000-8000-000000000001"
            )
        )
        for _ in 0 ..< 20 { await Task.yield() }

        #expect(await probe.reportCount == 0)
    }

    @Test("multiple successful receipts coalesce and serialize inventory publication")
    func successfulReceiptsCoalesceAndSerialize() async throws {
        let probe = PublicationProbe(delay: .milliseconds(10))
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()
        let receipt = try resultReceipt(for: result)

        for _ in 0 ..< 3 {
            await trigger.resultAccepted(request: result, receipt: receipt)
        }

        #expect(await eventually { await probe.reportCount == 2 })
        try? await Task.sleep(for: .milliseconds(25))
        #expect(await probe.reportCount == 2)
        #expect(await probe.maximumConcurrentReports == 1)
    }

    @Test("a burst of inventory triggers retains at most one follow-up publication")
    func inventoryTriggerBurstIsCoalesced() async {
        let probe = PublicationProbe(delay: .milliseconds(50))
        let publisher = publisher(probe: probe)

        for _ in 0 ..< 100 {
            await publisher.publish()
        }

        #expect(await eventually { await probe.reportCount >= 2 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await probe.reportCount == 2)
        #expect(await probe.maximumConcurrentReports == 1)
    }

    @Test("one stable-state signature is published once across a trigger burst")
    func stableStateSignatureIsDeduplicated() async {
        let probe = PublicationProbe(delay: .milliseconds(25))
        let publisher = publisher(probe: probe)
        let signature = Data(repeating: 0x51, count: 32)

        for _ in 0 ..< 10 {
            await publisher.publish(signature: signature)
        }

        #expect(await eventually { await probe.reportCount == 1 })
        try? await Task.sleep(for: .milliseconds(75))
        #expect(await probe.reportCount == 1)
    }

    @Test("only the signature of the uploaded inventory is acknowledged")
    func queuedSignatureIsNotAcknowledgedForDifferentReportedState() async {
        let probe = PublicationProbe()
        let queued = Data(repeating: 0x61, count: 32)
        let reported = Data(repeating: 0x62, count: 32)
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { _ in
                try await probe.report()
                return reported
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )

        await publisher.publish(signature: queued)
        #expect(await eventually { await probe.reportCount == 1 })
        try? await Task.sleep(for: .milliseconds(10))
        await publisher.publish(signature: queued)

        #expect(await eventually { await probe.reportCount == 2 })
    }

    @Test("the latest observed state replaces an obsolete pending signature")
    func latestActiveStateDropsObsoletePendingSignature() async {
        let probe = PublicationProbe(delay: .milliseconds(50))
        let publisher = publisher(probe: probe)
        let first = Data(repeating: 0x63, count: 32)
        let obsolete = Data(repeating: 0x64, count: 32)

        await publisher.publish(signature: first)
        await publisher.publish(signature: obsolete)
        await publisher.publish(signature: first)

        #expect(await eventually { await probe.reportCount == 1 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await probe.reportCount == 1)
    }

    @Test("a return to the last successful state remains pending behind a different report")
    func lastSuccessfulStateReplacesPendingBehindDifferentActiveState() async {
        let probe = PublicationProbe(delay: .milliseconds(25))
        let publisher = publisher(probe: probe)
        let first = Data(repeating: 0x65, count: 32)
        let second = Data(repeating: 0x66, count: 32)

        await publisher.publish(signature: first)
        #expect(await eventually { await probe.reportCount == 1 })
        #expect(await eventually { await probe.completedReportCount == 1 })
        await publisher.publish(signature: second)
        await publisher.publish(signature: first)

        #expect(await eventually { await probe.reportCount == 3 })
    }

    @Test("an uploaded signature satisfies the matching pending request")
    func reportedSignatureDropsMatchingPendingRequest() async {
        let probe = PublicationProbe(delay: .milliseconds(25))
        let requested = Data(repeating: 0x67, count: 32)
        let reported = Data(repeating: 0x68, count: 32)
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { _ in
                try await probe.report()
                return reported
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )

        await publisher.publish(signature: requested)
        await publisher.publish(signature: reported)

        #expect(await eventually { await probe.reportCount == 1 })
        try? await Task.sleep(for: .milliseconds(75))
        #expect(await probe.reportCount == 1)
    }

    @Test("an active requested signature remains pending until the upload confirms it")
    func activeRequestedSignatureWaitsForReportedConfirmation() async {
        let probe = PublicationProbe(delay: .milliseconds(25))
        let requested = Data(repeating: 0x69, count: 32)
        let reported = Data(repeating: 0x6a, count: 32)
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { _ in
                try await probe.report()
                return reported
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )

        await publisher.publish(signature: requested)
        await publisher.publish(signature: requested)

        #expect(await eventually { await probe.reportCount == 2 })
    }

    @Test("a stable-state scan before a managed result produces one publication")
    func scanBeforeManagedResultIsDeduplicated() async throws {
        let probe = PublicationProbe(delay: .milliseconds(25))
        let publisher = publisher(probe: probe)
        let signature = Data(repeating: 0x52, count: 32)
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { signature },
            publisher: publisher
        )
        let trigger = HomebrewInventoryPublicationTrigger(monitor: monitor)
        let result = try resultBytes()

        await monitor.scanForChanges()
        await trigger.resultAccepted(request: result, receipt: try resultReceipt(for: result))

        #expect(await eventually { await probe.reportCount == 1 })
        try? await Task.sleep(for: .milliseconds(75))
        #expect(await probe.reportCount == 1)
    }

    @Test("a managed result before a stable-state scan produces one publication")
    func managedResultBeforeScanIsDeduplicated() async throws {
        let probe = PublicationProbe(delay: .milliseconds(25))
        let publisher = publisher(probe: probe)
        let signature = Data(repeating: 0x53, count: 32)
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { signature },
            publisher: publisher
        )
        let trigger = HomebrewInventoryPublicationTrigger(monitor: monitor)
        let result = try resultBytes()

        await trigger.resultAccepted(request: result, receipt: try resultReceipt(for: result))
        await monitor.scanForChanges()

        #expect(await eventually { await probe.reportCount == 1 })
        try? await Task.sleep(for: .milliseconds(75))
        #expect(await probe.reportCount == 1)
    }

    @Test("a failed stable-state publication is retried by a later scan")
    func failedStableStatePublicationIsRetried() async {
        let probe = PublicationProbe(failures: [true, false])
        let publisher = publisher(probe: probe)
        let signature = Data(repeating: 0x54, count: 32)
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { signature },
            publisher: publisher
        )

        await monitor.scanForChanges()
        #expect(await eventually { await probe.reportCount == 1 })
        for _ in 0 ..< 20 { await Task.yield() }
        await monitor.scanForChanges()

        #expect(await eventually { await probe.reportCount == 2 })
    }

    @Test("a scan restores the previous inventory after an intervening report lost its reply")
    func restoredInventoryAfterLostReply() async throws {
        let original = Data(repeating: 0x51, count: 32)
        let changed = Data(repeating: 0x52, count: 32)
        let scanner = StableStateScanProbe([.success(original), .success(changed), .success(original)])
        let probe = PublicationProbe(failures: [false, true, false])
        let store = BrewMDMDaemonStatusStore(operationProjection: { nil }, upgradeDeferralProjection: { [] })
        store.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { try scanner.scan() },
            publisher: HomebrewInventoryPublicationPublisher(
                report: { signature in
                    try await probe.report()
                    return signature
                },
                statusStore: store,
                now: { 123 }
            )
        )

        await monitor.publishStartupInventory()
        try #require(await eventually { store.daemonStatus().lastCheckInAt == 123 })
        await monitor.scanForChanges()
        try #require(await eventually { store.daemonStatus().blockingReason == .inventoryPublicationUnavailable })
        await monitor.scanForChanges()

        #expect(await eventually { store.daemonStatus().state == .enrolled })
        #expect(await probe.completedReportCount == 3)
    }

    @Test("the first successful scan after startup scan failure publishes inventory")
    func firstSuccessfulScanAfterStartupFailurePublishes() async {
        let probe = PublicationProbe()
        let publisher = publisher(probe: probe)
        let signature = Data(repeating: 0x55, count: 32)
        let scanner = StableStateScanProbe([
            .failure(.unavailable),
            .success(signature),
        ])
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { try scanner.scan() },
            publisher: publisher
        )

        await monitor.publishStartupInventory()
        #expect(await eventually { await probe.reportCount == 1 })
        for _ in 0 ..< 20 { await Task.yield() }
        await monitor.scanForChanges()

        #expect(await eventually { await probe.reportCount == 2 })
    }

    @Test("a startup fallback upload does not acknowledge an unobserved stable state")
    func startupFallbackUploadDoesNotAcknowledgeUnobservedState() async {
        let probe = PublicationProbe()
        let signature = Data(repeating: 0x57, count: 32)
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { _ in
                try await probe.report()
                return signature
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )
        let scanner = StableStateScanProbe([
            .failure(.unavailable),
            .success(signature),
        ])
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { try scanner.scan() },
            publisher: publisher
        )

        await monitor.publishStartupInventory()
        #expect(await eventually { await probe.reportCount == 1 })
        for _ in 0 ..< 20 { await Task.yield() }
        await monitor.scanForChanges()

        #expect(await eventually { await probe.reportCount == 2 })
    }

    @Test("cancelling the periodic monitor prevents a later scan")
    func periodicMonitorStopsOnCancellation() async {
        let publicationProbe = PublicationProbe()
        let scanProbe = StableStateScanProbe([
            .success(Data(repeating: 0x56, count: 32)),
        ])
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { try scanProbe.scan() },
            publisher: publisher(probe: publicationProbe)
        )

        let task = Task { await monitor.run() }
        for _ in 0 ..< 20 { await Task.yield() }
        task.cancel()
        await task.value

        #expect(scanProbe.callCount == 0)
        #expect(await publicationProbe.reportCount == 0)
    }

    @Test("cancelling during a periodic scan prevents a late publication")
    func periodicMonitorCancellationDuringScanPreventsPublication() async {
        let publicationProbe = PublicationProbe()
        let logger = EndpointLogRecorder()
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { signature in
                try await publicationProbe.report()
                return signature
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            logger: logger,
            now: { 123 }
        )
        let scanProbe = BlockingStableStateScanProbe(
            signature: Data(repeating: 0x58, count: 32)
        )
        let monitor = HomebrewInventoryChangeMonitor(
            scan: { scanProbe.scan() },
            publisher: publisher,
            scanInterval: .zero,
            sleep: { _ in }
        )

        let task = Task { await monitor.run() }
        #expect(await eventually { scanProbe.hasStarted })
        task.cancel()
        scanProbe.release()
        await task.value

        #expect(!logger.records.contains { $0.event == .inventoryCollectionTriggered })
        #expect(await publicationProbe.reportCount == 0)
    }

    @Test("a later successful publication clears a stale publication failure")
    func publicationSuccessClearsStaleFailure() async {
        let probe = PublicationProbe(failures: [true, false])
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let logger = EndpointLogRecorder()
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { signature in
                try await probe.report()
                return signature
            },
            statusStore: statusStore,
            logger: logger,
            now: { 123 }
        )

        await publisher.publish()
        await publisher.publish()

        // The success log follows the status write; the report count precedes both.
        #expect(await eventually { logger.records.contains { $0.event == .inventoryPublished } })
        #expect(await probe.reportCount == 2)
        let snapshot = statusStore.daemonStatus()
        #expect(snapshot.state.rawValue == "enrolled")
        #expect(snapshot.blockingReason == nil)
        #expect(snapshot.lastCheckInAt == 123)
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryPublicationFailed,
            cause: .inventoryUnavailable
        )))
        #expect(logger.records.last == BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryPublished
        ))
    }

    @Test("repeated scan and upload disagreement backs off without acknowledging the scan")
    func persistentScanMismatch() async throws {
        let probe = PublicationProbe()
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cask = prefix.appendingPathComponent("Caskroom/example-app")
        try FileManager.default.createDirectory(at: cask.appendingPathComponent("2"), withIntermediateDirectories: true)
        let scanner = HomebrewInventoryStableStateScanner(testPrefix: prefix)
        let latch = HomebrewInventoryReportedSignatureLatch()
        let installed = HomebrewInventoryContentV1(
            hashRevision: "test", sourceFormat: "test", formulae: [],
            casks: [.init(
                identity: .init(kind: .cask, tap: "homebrew/cask", token: "example-app"),
                installedVersion: "2", pinned: false, pinnedVersion: nil, autoUpdates: false, outdated: false
            )]
        )
        #expect(try scanner.signature() == HomebrewInventoryStableStateScanner.signature(for: installed))
        // The scan also sees a leftover directory that the upload does not list.
        try FileManager.default.createDirectory(at: cask.appendingPathComponent("1"), withIntermediateDirectories: true)
        #expect(try scanner.signature() != HomebrewInventoryStableStateScanner.signature(for: installed))
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { _ in
                try await probe.report()
                await latch.record(installed, catalogue: [])
                return await latch.consume()
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )
        let monitor = HomebrewInventoryChangeMonitor(
            scanner: scanner, catalogue: HomebrewInventoryPolicyCatalogue { [] }, publisher: publisher
        )
        for expected in [1, 2, 2, 3, 3, 3, 3, 4] {
            await monitor.scanForChanges()
            try #require(await eventually { await !publisher.isPublishing })
            #expect(await probe.reportCount == expected)
        }
        try FileManager.default.createDirectory(at: cask.appendingPathComponent("3"), withIntermediateDirectories: true)
        await monitor.scanForChanges()
        #expect(await eventually { await probe.reportCount == 5 })
    }

    @Test("a failing custom attribute retries alone and backs off until it succeeds")
    func retryOnlyCustomAttribute() async throws {
        let inventory = PublicationProbe()
        let edges = PublicationProbe()
        let attributes = PublicationProbe(failures: [true, true, false])
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { signature in
                try await inventory.report()
                return signature
            },
            dependencyEdgesReport: { try await edges.report() },
            customAttributeReport: { try await attributes.report() },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )
        let monitor = HomebrewInventoryChangeMonitor(scan: { Data([1]) }, publisher: publisher)
        for expected in [1, 2, 2, 3, 3] {
            await monitor.scanForChanges()
            try #require(await eventually { await !publisher.isPublishing })
            #expect(await attributes.reportCount == expected)
            #expect(await inventory.reportCount == 1)
            #expect(await edges.reportCount == 1)
        }
    }

    @Test("a secondary artefact failure does not relabel a successful inventory snapshot")
    func secondaryFailureDoesNotRelabelSnapshotSuccess() async {
        let inventoryProbe = PublicationProbe()
        let dependencyProbe = DependencyEdgesPublicationProbe(failures: [true, false])
        let customAttributeProbe = PublicationProbe()
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        let logger = EndpointLogRecorder()
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { signature in
                try await inventoryProbe.report()
                return signature
            },
            dependencyEdgesReport: { try await dependencyProbe.report() },
            customAttributeReport: { try await customAttributeProbe.report() },
            statusStore: statusStore,
            logger: logger,
            now: { 123 }
        )

        let signature = Data(repeating: 0x59, count: 32)
        await publisher.publish(signature: signature)

        #expect(await eventually { await customAttributeProbe.reportCount == 1 })
        #expect(await eventually { await !publisher.isPublishing })
        await publisher.publish(signature: signature)
        #expect(await eventually { await dependencyProbe.reportCount == 2 })
        #expect(await inventoryProbe.reportCount == 1)
        #expect(await customAttributeProbe.reportCount == 1)
        let snapshot = statusStore.daemonStatus()
        #expect(snapshot.state == .enrolled)
        #expect(snapshot.blockingReason == nil)
        #expect(snapshot.lastCheckInAt == 123)
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryPublished
        )))
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .dependencyEdgesPublicationFailed,
            cause: .invalidDependencyReport
        )))
        #expect(!logger.records.contains { $0.event == .inventoryPublicationFailed })
    }

    @Test("dependency edge refusal names invalid brew output before session acquisition")
    func dependencyEdgesRefusalNamesInvalidBrewOutput() async throws {
        let formula = try JSONDecoder().decode(
            HomebrewFormulaIdentityV1.self,
            from: Data(#"{"tap":"homebrew/core","token":"git"}"#.utf8)
        )
        let collector = HomebrewDependencyEdgeCollector(
            runner: InvalidDependencyOutputFixture(), clock: FixedInventoryClock()
        )
        let sessions = NoDependencyPublicationSessionFixture()
        let origin = try #require(URL(string: "https://device.example.invalid"))
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
        let reporter = HomebrewDependencyEdgesReportClient(
            collect: { try await collector.collect(formulae: [formula]) },
            sessionAcquirer: sessions,
            transport: transport
        )
        let logger = EndpointLogRecorder()
        let statusStore = BrewMDMDaemonStatusStore(operationProjection: { nil })
        statusStore.update(BrewMDMDaemonStatusSnapshot(state: .enrolled))
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { $0 },
            dependencyEdgesReport: { try await reporter.report() },
            statusStore: statusStore,
            logger: logger,
            now: { 123 }
        )

        await publisher.publish()

        #expect(await eventually { logger.records.contains { $0.event == .dependencyEdgesPublicationFailed } })
        let record = try #require(logger.records.first { $0.event == .dependencyEdgesPublicationFailed })
        #expect(record.message == "event=dependency-edges-publication-failed cause=invalid-dependency-output")
        #expect(await sessions.requested == false)
    }

    @Test("a custom attribute failure is named without relabelling the snapshot")
    func customAttributeFailureIsNamed() async {
        let logger = EndpointLogRecorder()
        let publisher = HomebrewInventoryPublicationPublisher(
            report: { signature in signature },
            customAttributeReport: {
                throw AgentHTTPTransportError.transportFailed
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            logger: logger,
            now: { 123 }
        )

        await publisher.publish()

        #expect(await eventually {
            logger.records.contains { $0.event == .customAttributePublicationFailed }
        })
        #expect(logger.records.contains(BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .customAttributePublicationFailed,
            cause: .transportFailure
        )))
        #expect(!logger.records.contains { $0.event == .inventoryPublicationFailed })
    }

    @Test("the inventory collection boundary records the collector's bounded cause")
    func inventoryCollectionBoundaryPreservesCollectorCause() async {
        let logger = EndpointLogRecorder()
        let boundary = HomebrewInventoryCollectionLoggingBoundary(logger: logger)
        let collector = HomebrewInventoryCollector(
            runner: FailingInventoryCommandRunner(),
            clock: FixedInventoryClock()
        )

        await #expect(throws: HomebrewInventoryCollectorError.inventoryCommandFailed) {
            _ = try await boundary.collect {
                try await collector.collect(agentVersion: "test", catalogueFormulaIdentities: [])
            }
        }
        #expect(logger.records == [BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryCollectionFailed,
            cause: .inventoryCommandFailed
        )])
    }

    @Test("the inventory collection log retains the protocol failure and path")
    func inventoryCollectionBoundaryRetainsProjectionDiagnostic() async {
        let logger = EndpointLogRecorder()
        let boundary = HomebrewInventoryCollectionLoggingBoundary(logger: logger)
        let error = HomebrewInventoryCollectorError.invalidInventoryProjection(
            .init(.limitExceeded, path: ["formulae", "13", "license"])
        )

        await #expect(throws: error) {
            _ = try await boundary.collect { () async throws -> Bool in
                throw error
            }
        }
        #expect(logger.records == [BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .inventoryCollectionFailed,
            cause: .invalidInventorySourceDiagnostic(
                "protocol-limit-exceeded-at-formulae-13-license"
            )
        )])
    }

    @Test(
        "failure terminal logging preserves prelaunch and post-start dispositions",
        arguments: [
            ("prelaunch", BrewMDMEndpointLogDisposition.prelaunchFailed),
            ("post-start", BrewMDMEndpointLogDisposition.postStartFailed),
        ]
    )
    func failureTerminalDisposition(
        stage: String,
        expected: BrewMDMEndpointLogDisposition
    ) throws {
        #expect(
            HomebrewRemoteOperationTerminalLogDisposition.failure(
                request: try failureRequest(stage: stage),
                receipt: try failureReceipt(stage: stage)
            ) == expected
        )
    }

    @Test("startup and terminal successes share the same inventory publisher")
    func startupAndTerminalSuccessSharePublisher() async throws {
        let probe = PublicationProbe()
        let publisher = publisher(probe: probe)
        let trigger = HomebrewInventoryPublicationTrigger(publisher: publisher)
        let result = try resultBytes()

        await publisher.publish()
        await trigger.resultAccepted(request: result, receipt: try resultReceipt(for: result))

        #expect(await eventually { await probe.reportCount == 2 })
    }

    @Test("target authority rereads the binding and signing key")
    func targetAuthorityRereadsSources() async throws {
        let key = CompositionSigningKey()
        let fingerprint = Data(SHA256.hash(data: try await key.publicKeyX963()))
        let first = try binding(
            deviceID: "10000000-0000-4000-8000-000000000001",
            fingerprint: fingerprint
        )
        let second = try binding(
            deviceID: "10000000-0000-4000-8000-000000000002",
            fingerprint: fingerprint
        )
        let bindingStore = CompositionBindingStore([first, second])
        let keyProvider = CompositionKeyProvider([key, key])
        let provider = HomebrewRemoteTargetBindingProvider(
            bindingStore: bindingStore,
            keyProvider: keyProvider
        )

        let firstAuthority = try await provider.currentTargetBinding()
        let secondAuthority = try await provider.currentTargetBinding()

        #expect(firstAuthority.endpointID == first.deviceID)
        #expect(secondAuthority.endpointID == second.deviceID)
        #expect(bindingStore.readCount == 2)
        #expect(await keyProvider.loadCount == 2)
    }

    @Test("target authority fails closed when the live signing key changes")
    func targetAuthorityRejectsChangedKey() async throws {
        let enrolledKey = CompositionSigningKey()
        let replacementKey = CompositionSigningKey()
        let enrolledFingerprint = Data(
            SHA256.hash(data: try await enrolledKey.publicKeyX963())
        )
        let provider = HomebrewRemoteTargetBindingProvider(
            bindingStore: CompositionBindingStore([
                try binding(
                    deviceID: "10000000-0000-4000-8000-000000000001",
                    fingerprint: enrolledFingerprint
                ),
            ]),
            keyProvider: CompositionKeyProvider([replacementKey])
        )

        await #expect(throws: HomebrewRemoteOperationCompositionError.unavailable) {
            try await provider.currentTargetBinding()
        }
    }

    private func binding(
        deviceID: String,
        fingerprint: Data
    ) throws -> BrewMDMEnrollmentBinding {
        try BrewMDMEnrollmentBinding(
            origin: "https://control.example.test",
            instanceID: "20000000-0000-4000-8000-000000000001",
            deviceID: deviceID,
            keyID: "30000000-0000-4000-8000-000000000001",
            keyFingerprint: fingerprint,
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: 1,
            platform: "macos",
            homebrewPrefix: "/opt/homebrew"
        )
    }

    private func publisher(
        probe: PublicationProbe
    ) -> HomebrewInventoryPublicationPublisher {
        HomebrewInventoryPublicationPublisher(
            report: { signature in
                try await probe.report()
                return signature
            },
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 123 }
        )
    }

    private func resultBytes() throws -> Data {
        try JSONEncoder().encode(result())
    }

    private func result() -> OperationResultV1 {
        OperationResultV1(
            operationId: "10000000-0000-4000-8000-000000000001",
            deliveryAttemptId: "20000000-0000-4000-8000-000000000001",
            offerDigest: digest(0x11),
            journalDigest: digest(0x22),
            postStateDigest: digest(0x33),
            containmentReportDigest: digest(0x44),
            outputManifest: .init(
                disposition: "not-captured",
                chunkDigests: [],
                aggregateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    Data(SHA256.hash(data: Data()))
                ),
                redactedBytes: 0,
                truncated: false
            ),
            completedAt: 9
        )
    }

    private func resultReceipt(
        for bytes: Data,
        targetState: String = "succeeded",
        operationID: String? = nil
    ) throws -> Data {
        let request = try decodeOperationResultV1(bytes)
        let manifestDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            try hashOperationV1(.outputManifest(request.outputManifest))
        )
        return Data(
            #"{"schemaId":"urn:brewmdm:protocol:operation-result-receipt:v1","protocolVersion":1,"operationId":"\#(operationID ?? request.operationId)","deliveryAttemptId":"\#(request.deliveryAttemptId)","offerDigest":"\#(request.offerDigest)","containmentReportDigest":"\#(request.containmentReportDigest)","outputManifestDigest":"\#(manifestDigest)","targetState":"\#(targetState)","acceptedAt":10}"#
                .utf8
        )
    }

    private func digest(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }

    private func failureRequest(stage: String) throws -> Data {
        let reason = stage == "prelaunch"
            ? "policy-changed"
            : "report-construction-or-reservation-unavailable"
        return Data(
            #"{"schemaId":"urn:brewmdm:protocol:operation-failure-request:v1","protocolVersion":1,"operationId":"10000000-0000-4000-8000-000000000001","deliveryAttemptId":"20000000-0000-4000-8000-000000000001","offerDigest":"\#(digest(0x11))","journalDigest":"\#(digest(0x22))","stage":"\#(stage)","failureReason":"\#(reason)","failedAt":9}"#.utf8
        )
    }

    private func failureReceipt(stage: String) throws -> Data {
        let reason = stage == "prelaunch"
            ? "policy-changed"
            : "report-construction-or-reservation-unavailable"
        return Data(
            #"{"schemaId":"urn:brewmdm:protocol:operation-failure-receipt:v1","protocolVersion":1,"operationId":"10000000-0000-4000-8000-000000000001","deliveryAttemptId":"20000000-0000-4000-8000-000000000001","offerDigest":"\#(digest(0x11))","journalDigest":"\#(digest(0x22))","stage":"\#(stage)","failureReason":"\#(reason)","targetState":"failed","acceptedAt":10}"#.utf8
        )
    }

    private func eventually(
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0 ..< 1_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }
}

private actor OfferReceptionProbe {
    private let webSocketResult: Result<Data, AgentHTTPTransportError>
    private let longPollResult: Result<Data?, AgentHTTPTransportError>
    private(set) var webSocketCredential: DeviceSessionCredential?
    private(set) var longPollCredential: DeviceSessionCredential?

    init(
        webSocketResult: Result<Data, AgentHTTPTransportError>,
        longPollResult: Result<Data?, AgentHTTPTransportError> = .success(nil)
    ) {
        self.webSocketResult = webSocketResult
        self.longPollResult = longPollResult
    }

    func webSocket(_ credential: DeviceSessionCredential) throws -> Data {
        webSocketCredential = credential
        return try webSocketResult.get()
    }

    func longPoll(_ credential: DeviceSessionCredential) throws -> Data? {
        longPollCredential = credential
        return try longPollResult.get()
    }
}

private actor OperationSessionRepairFixture: DeviceSessionAcquiring {
    private let rejected: DeviceSessionCredential
    private let replacement: DeviceSessionCredential
    private var active: DeviceSessionCredential?
    private(set) var acquisitionCount = 0
    private(set) var invalidationCount = 0

    init(
        rejected: DeviceSessionCredential,
        replacement: DeviceSessionCredential
    ) {
        self.rejected = rejected
        self.replacement = replacement
        active = rejected
    }

    func acquireSession() throws -> DeviceSessionCredential {
        acquisitionCount += 1
        guard let active else { throw DeviceSessionAcquisitionError.terminal }
        return active
    }

    func invalidateSession(rejectedCredential: DeviceSessionCredential) {
        guard active === rejectedCredential else { return }
        invalidationCount += 1
        active = rejectedCredential === rejected ? replacement : nil
    }
}

private actor SessionRepairOfferProbe {
    private let rejected: DeviceSessionCredential
    private let replacement: DeviceSessionCredential
    private(set) var webSocketCredentials: [DeviceSessionCredential] = []
    private(set) var longPollCredential: DeviceSessionCredential?

    init(
        rejected: DeviceSessionCredential,
        replacement: DeviceSessionCredential
    ) {
        self.rejected = rejected
        self.replacement = replacement
    }

    func webSocket(_ credential: DeviceSessionCredential) throws -> Data {
        webSocketCredentials.append(credential)
        if credential === rejected {
            throw AgentOperationAuthenticationError.unauthorized
        }
        guard credential === replacement else {
            throw AgentHTTPTransportError.invalidRequest
        }
        throw AgentHTTPTransportError.transportFailed
    }

    func longPoll(_ credential: DeviceSessionCredential) -> Data? {
        longPollCredential = credential
        return Data("fallback".utf8)
    }
}

private actor PublicationProbe {
    private var failures: [Bool]
    private let delay: Duration
    private(set) var reportCount = 0
    private(set) var completedReportCount = 0
    private var activeReports = 0
    private(set) var maximumConcurrentReports = 0

    init(failures: [Bool] = [], delay: Duration = .zero) {
        self.failures = failures
        self.delay = delay
    }

    func report() async throws {
        let shouldFail = failures.isEmpty ? false : failures.removeFirst()
        reportCount += 1
        activeReports += 1
        maximumConcurrentReports = max(maximumConcurrentReports, activeReports)
        if delay != .zero {
            try await Task.sleep(for: delay)
        }
        activeReports -= 1
        completedReportCount += 1
        if shouldFail { throw PublicationProbeError.unavailable }
    }
}

private enum PublicationProbeError: Error { case unavailable }

private struct InvalidDependencyOutputFixture: HomebrewDependencyCommandRunning {
    func dependencies(for formula: String, observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data("invalid/two-components\n".utf8))
    }

    func dependencies(forEach formulae: [String], observation: HomebrewDependencyObservation) async throws -> HomebrewCommandOutput {
        HomebrewCommandOutput(stdout: Data("git: invalid/two-components\n".utf8))
    }
}

private actor NoDependencyPublicationSessionFixture: DeviceSessionAcquiring {
    private(set) var requested = false

    func acquireSession() throws -> DeviceSessionCredential {
        requested = true
        throw DeviceSessionAcquisitionError.terminal
    }

    func invalidateSession(rejectedCredential: DeviceSessionCredential) {}
}

private actor DependencyEdgesPublicationProbe {
    private var failures: [Bool]
    private(set) var reportCount = 0

    init(failures: [Bool]) {
        self.failures = failures
    }

    func report() throws {
        let shouldFail = failures.isEmpty ? false : failures.removeFirst()
        reportCount += 1
        if shouldFail { throw HomebrewDependencyEdgesReportError.invalidReport }
    }
}

private final class StableStateScanProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<Data, HomebrewInventoryStableStateScannerError>]
    private var calls = 0

    init(_ results: [Result<Data, HomebrewInventoryStableStateScannerError>]) {
        self.results = results
    }

    var callCount: Int { lock.withLock { calls } }

    func scan() throws -> Data {
        try lock.withLock {
            calls += 1
            guard !results.isEmpty else {
                throw HomebrewInventoryStableStateScannerError.unavailable
            }
            return try results.removeFirst().get()
        }
    }
}

private final class BlockingStableStateScanProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let signature: Data
    private var started = false

    init(signature: Data) {
        self.signature = signature
    }

    var hasStarted: Bool { lock.withLock { started } }

    func scan() -> Data {
        lock.withLock { started = true }
        gate.wait()
        return signature
    }

    func release() {
        gate.signal()
    }
}

private struct FailingInventoryCommandRunner: HomebrewCommandRunning {
    func run(_: HomebrewCommand) async throws -> HomebrewCommandOutput {
        throw PublicationProbeError.unavailable
    }
}

private struct FixedInventoryClock: HomebrewInventoryClock {
    func now() async -> Date { Date(timeIntervalSince1970: 0) }
}

private final class CompositionBindingStore:
    BrewMDMEnrollmentBindingStoring, @unchecked Sendable
{
    // Omits production descriptor safety, v4 signature verification, durability,
    // immutable replay refusal, and platform-prefix validation. Composition
    // tests provide already validated bindings and assert read orchestration.
    private let lock = NSLock()
    private var bindings: [BrewMDMEnrollmentBinding]
    private var reads = 0

    init(_ bindings: [BrewMDMEnrollmentBinding]) {
        self.bindings = bindings
    }

    var readCount: Int { lock.withLock { reads } }

    func read(verifyingWith _: Data) throws -> BrewMDMEnrollmentBinding {
        try lock.withLock {
            guard !bindings.isEmpty else { throw BrewMDMEnrollmentBindingError.absent }
            reads += 1
            return bindings.removeFirst()
        }
    }

    func persist(
        _: BrewMDMEnrollmentBinding,
        signature _: Data,
        verifyingWith _: Data
    ) throws {
        throw BrewMDMEnrollmentBindingError.persistence
    }
}

private actor CompositionKeyProvider: DeviceIdentityKeyProvider {
    private var keys: [any DeviceIdentitySigningKey]
    private(set) var loadCount = 0

    init(_ keys: [any DeviceIdentitySigningKey]) {
        self.keys = keys
    }

    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey {
        guard !keys.isEmpty else { throw DeviceIdentityError.keyCreationFailed }
        loadCount += 1
        return keys.removeFirst()
    }
}

private final class CompositionSigningKey:
    DeviceIdentitySigningKey, @unchecked Sendable
{
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()

    func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }

    func sign(
        _ message: Data,
        purpose _: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}
