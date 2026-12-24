import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMInventoryCollector

@Suite("Pending app running-state observer")
struct PendingAppRunningStateObserverTests {
    private let sampledAt: UInt64 = 1_797_150_000

    @Test("a pending app pass distinguishes path bytes and recognises mixed-case bundles")
    func pendingAppPathSpellings() {
        let first = "/Applications/K.app"
        let second = "/Applications/\u{212A}.app"
        let mixed = "/Applications/Editor.APP"
        let marked = "/\u{301}Tools/App.app"
        let sample = [first, second, mixed, marked].map { $0 + "/Contents/MacOS/Tool" }.joined(separator: "\n")
        let runner = FixtureProcessRunner(result: .init(exitStatus: 0, stdout: Data(sample.utf8)))
        let observer = DarwinPendingAppRunningStateObserver(
            processRunner: runner,
            bundleIdentifierReader: { path, _ in
                if path.utf8.elementsEqual(second.utf8) { return .identifier("example.invalid.second") }
                if path == marked { return .identifier("example.invalid.marked") }
                if path == mixed { return .identifier("example.invalid.editor") }
                return .identifier("example.invalid.first")
            }
        ).observationPass()
        for identifier in ["example.invalid.second", "example.invalid.editor", "example.invalid.marked"] {
            #expect(observer.observeRunningState(bundleIdentifier: identifier, sampledAt: sampledAt) == .init(
                result: .observed, observedAt: sampledAt, runningState: .running
            ))
        }
    }

    @Test("detects direct and helper-backed running apps and reopen transitions")
    func detectsRunningAndReopenTransitions() {
        let bundles: [String: AppBundleIdentifierLookup] = [
            "/Applications/Sample Tool.app": .identifier("example.invalid.SampleTool"),
            "/Applications/Sample Tool.app/Contents/Frameworks/Sample Helper.app": .identifier(
                "example.invalid.SampleTool.Helper"
            ),
            "/Applications/Other App.app": .identifier("example.invalid.OtherApp"),
        ]
        let directRunner = FixtureProcessRunner(result: AppObservationProcessResult(
            exitStatus: 0,
            stdout: Data("""
            /sbin/launchd
            /Applications/Sample Tool.app/Contents/MacOS/Sample Tool
            /Applications/Other App.app/Contents/MacOS/Other App
            """.utf8)
        ))
        let directObserver = DarwinPendingAppRunningStateObserver(
            processRunner: directRunner,
            bundleIdentifierReader: { path, _ in bundles[path] ?? .missing }
        )

        #expect(
            directObserver.observeRunningState(
                bundleIdentifier: "example.invalid.SampleTool",
                sampledAt: sampledAt
            ) == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
        )
        #expect(
            directObserver.observeRunningState(
                bundleIdentifier: "example.invalid.sampletool",
                sampledAt: sampledAt
            ) == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .notRunning)
        )

        let helperOnlyRunner = FixtureProcessRunner(result: AppObservationProcessResult(
            exitStatus: 0,
            stdout: Data("""
            /Applications/Sample Tool.app/Contents/Frameworks/Sample Helper.app/Contents/MacOS/Sample Helper
            """.utf8)
        ))
        let helperObserver = DarwinPendingAppRunningStateObserver(
            processRunner: helperOnlyRunner,
            bundleIdentifierReader: { path, _ in bundles[path] ?? .missing }
        )
        #expect(
            helperObserver.observeRunningState(
                bundleIdentifier: "example.invalid.SampleTool",
                sampledAt: sampledAt
            ) == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
        )

        let closedRunner = FixtureProcessRunner(result: AppObservationProcessResult(
            exitStatus: 0,
            stdout: Data("/Applications/Other App.app/Contents/MacOS/Other App\n".utf8)
        ))
        let closedObserver = DarwinPendingAppRunningStateObserver(
            processRunner: closedRunner,
            bundleIdentifierReader: { path, _ in bundles[path] ?? .missing }
        )
        #expect(
            closedObserver.observeRunningState(
                bundleIdentifier: "example.invalid.SampleTool",
                sampledAt: sampledAt
            ) == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .notRunning)
        )
        #expect(
            directObserver.observeRunningState(
                bundleIdentifier: "example.invalid.SampleTool",
                sampledAt: sampledAt + 30
            ) == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt + 30, runningState: .running)
        )
    }

    @Test("unresolved process paths prevent a negative observation but preserve a visible match")
    func unresolvedProcessPaths() {
        for output in ["", "/sbin/launchd\n(Sample Tool)\n", "Sample Tool\n"] {
            let observer = DarwinPendingAppRunningStateObserver(
                processRunner: FixtureProcessRunner(result: .init(exitStatus: 0, stdout: Data(output.utf8)))
            )
            #expect(
                observer.observeRunningState(bundleIdentifier: "example.invalid.SampleTool", sampledAt: sampledAt)
                    == PendingAppEvidenceV1(result: .unknown)
            )
        }
        let mixed = DarwinPendingAppRunningStateObserver(
            processRunner: FixtureProcessRunner(result: .init(
                exitStatus: 0,
                stdout: Data("  42 (Sample Tool)\n  44 /Applications/Other.app/Contents/MacOS/Other\n".utf8)
            )),
            bundleIdentifierReader: { _, _ in .identifier("example.invalid.Other") }
        )
        #expect(
            mixed.observeRunningState(bundleIdentifier: "example.invalid.Other", sampledAt: sampledAt)
                == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
        )
    }

    @Test("cross-user paths resolve by PID and truncated names alone prove nothing")
    func resolvesHiddenPaths() {
        let output = Data("  42 (Sample Tool)\n  43 (AppAutoPatchRoot)\n".utf8)
        let result = AppObservationProcessResult(exitStatus: 0, stdout: output)
        let runner = FixtureProcessRunner(result: result, paths: [
            42: "/Applications/Sample Tool.app/Contents/MacOS/Sample Tool",
            43: "/Library/PrivilegedHelperTools/AppAutoPatchRootHelper",
        ])
        let observer = DarwinPendingAppRunningStateObserver(
            processRunner: runner,
            bundleIdentifierReader: { path, _ in
                path == "/Applications/Sample Tool.app" ? .identifier("example.invalid.SampleTool") : .missing
            }
        )
        #expect(
            observer.observeRunningState(bundleIdentifier: "example.invalid.SampleTool", sampledAt: sampledAt)
                == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
        )
        let unresolved = FixtureProcessRunner(result: result)
        #expect(
            DarwinPendingAppRunningStateObserver(processRunner: unresolved)
                .observeRunningState(bundleIdentifier: "example.invalid.SampleTool", sampledAt: sampledAt)
                == PendingAppEvidenceV1(result: .unknown)
        )
    }

    @Test("a sampled app path with missing metadata does not prove the app stopped")
    func missingBundleMetadataDoesNotProveAbsence() throws {
        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let app = scratch.appendingPathComponent("Sample Tool.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = contents.appendingPathComponent("Info.plist")
        let bundleID = "example.invalid.SampleTool"
        try writeObservationPlist(["CFBundleIdentifier": bundleID], to: plist)

        let runner = FixtureProcessRunner(result: .init(
            exitStatus: 0,
            stdout: Data("  1 /sbin/launchd\n  42 \(contents.path)/MacOS/Sample Tool\n".utf8)
        ))
        let observer = DarwinPendingAppRunningStateObserver(processRunner: runner)
        #expect(observer.observeRunningState(bundleIdentifier: bundleID, sampledAt: sampledAt) == .init(
            result: .observed, observedAt: sampledAt, runningState: .running
        ))

        try FileManager.default.removeItem(at: plist)
        #expect(observer.observeRunningState(bundleIdentifier: bundleID, sampledAt: sampledAt) == .init(result: .unknown))
        try FileManager.default.removeItem(at: app)
        #expect(observer.observeRunningState(bundleIdentifier: bundleID, sampledAt: sampledAt) == .init(result: .unknown))

        let withoutAppProcess = DarwinPendingAppRunningStateObserver(
            processRunner: FixtureProcessRunner(result: .init(exitStatus: 0, stdout: Data("  1 /sbin/launchd\n".utf8)))
        )
        #expect(withoutAppProcess.observeRunningState(bundleIdentifier: bundleID, sampledAt: sampledAt) == .init(
            result: .observed, observedAt: sampledAt, runningState: .notRunning
        ))
    }

    @Test("fails closed to unknown on probe error, truncation, timeout, or unreadable bundles")
    func failsClosedToUnknownOnErrors() throws {
        let failingResults: [AppObservationProcessResult?] = [
            nil,
            AppObservationProcessResult(exitStatus: 1, stdout: Data()),
            AppObservationProcessResult(exitStatus: 0, stdout: Data(), truncated: true),
            AppObservationProcessResult(exitStatus: 0, stdout: Data(), timedOut: true),
            AppObservationProcessResult(exitStatus: 0, stdout: Data([0xFF, 0xFE])),
        ]
        for probeResult in failingResults {
            let observer = DarwinPendingAppRunningStateObserver(
                processRunner: FixtureProcessRunner(result: probeResult),
                bundleIdentifierReader: { _, _ in .missing }
            )
            #expect(
                observer.observeRunningState(
                    bundleIdentifier: "example.invalid.SampleTool",
                    sampledAt: sampledAt
                ) == PendingAppEvidenceV1(result: .unknown)
            )
        }

        let unreadableRunner = FixtureProcessRunner(result: AppObservationProcessResult(
            exitStatus: 0,
            stdout: Data("""
            /Applications/Unreadable.app/Contents/MacOS/Unreadable
            /Applications/Sample Tool.app/Contents/MacOS/Sample Tool
            """.utf8)
        ))
        let mixedObserver = DarwinPendingAppRunningStateObserver(
            processRunner: unreadableRunner,
            bundleIdentifierReader: { path, _ in
                path == "/Applications/Sample Tool.app"
                    ? .identifier("example.invalid.SampleTool")
                    : .unreadable
            }
        )
        #expect(
            mixedObserver.observeRunningState(
                bundleIdentifier: "example.invalid.SampleTool",
                sampledAt: sampledAt
            ) == PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
        )
        #expect(
            mixedObserver.observeRunningState(
                bundleIdentifier: "example.invalid.AbsentTool",
                sampledAt: sampledAt
            ) == PendingAppEvidenceV1(result: .unknown)
        )

        let overLimitObserver = DarwinPendingAppRunningStateObserver(
            processRunner: unreadableRunner,
            bundleIdentifierReader: { _, _ in .missing },
            maximumCandidateBundles: 1
        )
        #expect(
            overLimitObserver.observeRunningState(
                bundleIdentifier: "example.invalid.SampleTool",
                sampledAt: sampledAt
            ) == PendingAppEvidenceV1(result: .unknown)
        )

        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let linkedApp = scratch.appendingPathComponent("Linked.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: linkedApp, withIntermediateDirectories: true)
        let realPlist = scratch.appendingPathComponent("real-info.plist")
        try writeObservationPlist(["CFBundleIdentifier": "example.invalid.SampleTool"], to: realPlist)
        try FileManager.default.createSymbolicLink(
            atPath: linkedApp.appendingPathComponent("Info.plist").path,
            withDestinationPath: realPlist.path
        )
        #expect(
            DarwinPendingAppRunningStateObserver.readBundleIdentifier(
                atBundlePath: scratch.appendingPathComponent("Linked.app").path,
                maximumBytes: 4096
            ) == .unreadable
        )
    }
}

@Suite("App Auto-Patch 4 progress collector")
struct AppAutoPatchProgressCollectorTests {
    private let sampledAt: UInt64 = 1_797_140_600
    private let scopeIssuedAt: UInt64 = 1_797_140_000

    @Test("maps all five supported stages from real scratch App Auto-Patch 4 files")
    func mapsAllFiveStagesFromScratchDirectory() throws {
        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let appPath = try createAppAutoPatchBundle(in: scratch, shortVersion: "4.0.0", buildVersion: "301")
        let supportDir = scratch.appendingPathComponent("AppAutoPatch", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)

        let target = PatcherProgressScopeTarget(
            bundleIdentifier: "example.invalid.SampleTool",
            expectedPatcherRelease: "4.0.0-301",
            patcherLabel: "sample-tool",
            targetVersion: "2.1.0",
            issuedAt: scopeIssuedAt
        )
        let collector = AppAutoPatchProgressCollector(
            stateReader: DarwinAppAutoPatchStateReader(
                applicationBundlePath: appPath,
                supportDirectoryPath: supportDir.path,
                helperRunningProbe: { true }
            ),
            complianceFreshnessSeconds: 600,
            maxEvidenceAgeSeconds: 1_800
        )

        let discoveryAt = scopeIssuedAt + 60
        try writeComplianceFixture(ComplianceFixture(
            directory: supportDir,
            appVersion: "4.0.0 (301)",
            status: "Pending",
            pendingLabels: ["sample-tool"],
            brokenLabels: [],
            lastDiscoveryAt: discoveryAt,
            modifiedAt: discoveryAt
        ))
        #expect(
            collector.observeProgress(target: target, sampledAt: sampledAt)
                == PatcherProgressEvidenceV1(result: .observed, observedAt: discoveryAt, stage: .detected)
        )

        let stagedAt = discoveryAt + 60
        let stateDir = supportDir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let stagingJSON = """
        {"items":[{"label":"sample-tool","status":"staged","completed":true,\
        "targetVersion":"2.1.0","completedAt":"\(formatISO8601(stagedAt))"}]}
        """
        try Data(stagingJSON.utf8).write(to: stateDir.appendingPathComponent("staging.json"))
        #expect(
            collector.observeProgress(target: target, sampledAt: sampledAt)
                == PatcherProgressEvidenceV1(result: .observed, observedAt: stagedAt, stage: .staged)
        )

        let deferredAt = stagedAt + 60
        let deferralDir = supportDir.appendingPathComponent("deferral-events", isDirectory: true)
        try FileManager.default.createDirectory(at: deferralDir, withIntermediateDirectories: true)
        let deferralJSON = """
        {"label":"sample-tool","event":"user_deferred",\
        "targetVersion":"2.1.0","timestamp":"\(formatISO8601(deferredAt))"}
        """
        try Data(deferralJSON.utf8).write(to: deferralDir.appendingPathComponent("2026-12-13.json"))
        #expect(
            collector.observeProgress(target: target, sampledAt: sampledAt)
                == PatcherProgressEvidenceV1(result: .observed, observedAt: deferredAt, stage: .deferred)
        )

        // Upstream "success" maps at most to `.attempted` and never confirms installation.
        let attemptedAt = deferredAt + 60
        let attemptLine = """
        {"label":"sample-tool","status":"success","exitCode":0,\
        "version":"2.1.0","timestamp":"\(formatISO8601(attemptedAt))"}
        """
        try Data(attemptLine.utf8).write(to: supportDir.appendingPathComponent("receipts.jsonl"))
        #expect(
            collector.observeProgress(target: target, sampledAt: sampledAt)
                == PatcherProgressEvidenceV1(result: .observed, observedAt: attemptedAt, stage: .attempted)
        )

        let failedAt = attemptedAt + 60
        let failedLine = """
        {"label":"sample-tool","status":"failed","exitCode":12,\
        "version":"2.1.0","timestamp":"\(formatISO8601(failedAt))"}
        """
        try Data("\(attemptLine)\n\(failedLine)\n".utf8)
            .write(to: supportDir.appendingPathComponent("receipts.jsonl"))
        #expect(
            collector.observeProgress(target: target, sampledAt: sampledAt)
                == PatcherProgressEvidenceV1(result: .observed, observedAt: failedAt, stage: .failed)
        )
    }

    @Test("rejects interrupted staging, missing labels, unsupported stages, and equal-time ties")
    func rejectsInvalidStagesAndTies() throws {
        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let appPath = try createAppAutoPatchBundle(in: scratch, shortVersion: "4.0.0", buildVersion: "301")
        let supportDir = scratch.appendingPathComponent("AppAutoPatch", isDirectory: true)
        let stateDir = supportDir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        let target = PatcherProgressScopeTarget(
            bundleIdentifier: "example.invalid.SampleTool",
            expectedPatcherRelease: "4.0.0+301",
            patcherLabel: "sample-tool",
            targetVersion: "2.1.0",
            issuedAt: scopeIssuedAt
        )
        let eventTime = scopeIssuedAt + 100
        try writeComplianceFixture(ComplianceFixture(
            directory: supportDir,
            appVersion: "4.0.0 (301)",
            status: "Compliant",
            pendingLabels: [],
            brokenLabels: [],
            lastDiscoveryAt: eventTime,
            modifiedAt: eventTime
        ))
        let collector = AppAutoPatchProgressCollector(
            stateReader: DarwinAppAutoPatchStateReader(
                applicationBundlePath: appPath,
                supportDirectoryPath: supportDir.path,
                helperRunningProbe: { true }
            ),
            complianceFreshnessSeconds: 600,
            maxEvidenceAgeSeconds: 1_800
        )

        #expect(collector.observeProgress(target: target, sampledAt: sampledAt) == .init(result: .unknown))

        for rawStatus in ["downloading", "in_progress", "interrupted", "partial"] {
            let entry = """
            [{"label":"sample-tool","status":"\(rawStatus)","completed":false,\
            "targetVersion":"2.1.0","timestamp":"\(formatISO8601(eventTime))"}]
            """
            try Data(entry.utf8).write(to: stateDir.appendingPathComponent("staging.json"))
            #expect(collector.observeProgress(target: target, sampledAt: sampledAt) == .init(result: .unknown))
        }
        try FileManager.default.removeItem(at: stateDir.appendingPathComponent("staging.json"))

        let unsupportedReceipts = """
        {"label":"sample-tool","status":"installed","timestamp":"\(formatISO8601(eventTime))"}
        {"label":"sample-tool","status":"verified","timestamp":"\(formatISO8601(eventTime + 1))"}
        {"label":"sample-tool","status":"withdrawn","timestamp":"\(formatISO8601(eventTime + 2))"}
        {"label":"sample-tool","status":"skipped","timestamp":"\(formatISO8601(eventTime + 3))"}
        """
        try Data(unsupportedReceipts.utf8).write(to: supportDir.appendingPathComponent("receipts.jsonl"))
        #expect(collector.observeProgress(target: target, sampledAt: sampledAt) == .init(result: .unknown))

        let tiedReceipts = """
        {"label":"sample-tool","status":"deferred","version":"2.1.0","timestamp":"\(formatISO8601(eventTime + 10))"}
        {"label":"sample-tool","status":"failed","version":"2.1.0","timestamp":"\(formatISO8601(eventTime + 10))"}
        """
        try Data(tiedReceipts.utf8).write(to: supportDir.appendingPathComponent("receipts.jsonl"))
        #expect(collector.observeProgress(target: target, sampledAt: sampledAt) == .init(result: .unknown))
    }

    @Test("reads the documented stable 4.1.0 compliance shape for the approved build only")
    func readsStableComplianceSnapshot() throws {
        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let appPath = try createAppAutoPatchBundle(in: scratch, shortVersion: "4.1.0", buildVersion: "160")
        let discoveryAt = scopeIssuedAt + 60
        let snapshot = """
        {
          "status": "Pending",
          "pendingCount": 2,
          "pendingLabels": ["sample-tool", "another-tool"],
          "oldestPendingSince": "\(formatISO8601(discoveryAt))",
          "oldestPendingDays": 0,
          "brokenLabels": [],
          "lastDiscovery": "\(formatISO8601(discoveryAt))",
          "appVersion": "4.1.0"
        }
        """
        let complianceURL = scratch.appendingPathComponent("compliance.json")
        try Data(snapshot.utf8).write(to: complianceURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(discoveryAt))],
            ofItemAtPath: complianceURL.path
        )
        // An undocumented receipt shape must not override documented compliance.
        let unverifiedReceipt = """
        {"label":"sample-tool","status":"success","timestamp":"\(formatISO8601(discoveryAt + 1))"}

        """
        try Data(unverifiedReceipt.utf8).write(to: scratch.appendingPathComponent("receipts.jsonl"))
        let collector = AppAutoPatchProgressCollector(
            stateReader: DarwinAppAutoPatchStateReader(
                applicationBundlePath: appPath,
                supportDirectoryPath: scratch.path,
                helperRunningProbe: { false }
            ),
            complianceFreshnessSeconds: 900,
            maxEvidenceAgeSeconds: 1_200
        )
        func observe(release: String, label: String = "sample-tool", at time: UInt64) -> PatcherProgressEvidenceV1 {
            collector.observeProgress(target: PatcherProgressScopeTarget(
                bundleIdentifier: "example.invalid.SampleTool",
                expectedPatcherRelease: release,
                patcherLabel: label,
                targetVersion: "2.1.0",
                issuedAt: scopeIssuedAt
            ), sampledAt: time)
        }

        #expect(observe(release: "4.1.0.160", at: sampledAt) == .init(
            result: .observed, observedAt: discoveryAt, stage: .detected
        ))
        #expect(observe(release: "4.1.0.159", at: sampledAt) == .init(result: .unknown))
        #expect(observe(release: "4.1.0.160", label: "absent-tool", at: sampledAt) == .init(result: .unknown))
        #expect(observe(release: "4.1.0.160", at: discoveryAt + 1_800) == .init(
            result: .stale, observedAt: discoveryAt
        ))

        let unchecked = #"{"appVersion":"4.1.0","status":"Not checked","pendingCount":0,"pendingLabels":[]}"#
        try Data(unchecked.utf8).write(to: complianceURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(discoveryAt))],
            ofItemAtPath: complianceURL.path
        )
        #expect(observe(release: "4.1.0.160", at: sampledAt) == .init(result: .unknown))
    }

    @Test("scoped 4.1.0 ignores unproven progress and only reads the fixed installed report")
    func stableComplianceRequiresAttributableObservation() throws {
        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let appPath = try createAppAutoPatchBundle(in: scratch, shortVersion: "4.1.0", buildVersion: "160")
        let supportDir = scratch.appendingPathComponent("AppAutoPatch", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let discovered = scopeIssuedAt + 60
        let collector = AppAutoPatchProgressCollector(
            stateReader: DarwinAppAutoPatchStateReader(
                applicationBundlePath: appPath,
                supportDirectoryPath: supportDir.path,
                helperRunningProbe: { true }
            ),
            complianceFreshnessSeconds: 300,
            maxEvidenceAgeSeconds: 1_200
        )
        func observe(release: String = "4.1.0-160", issuedAt: UInt64? = nil, at time: UInt64) -> PatcherProgressEvidenceV1 {
            collector.observeProgress(target: PatcherProgressScopeTarget(
                bundleIdentifier: "example.invalid.SampleTool",
                expectedPatcherRelease: release,
                patcherLabel: "sample-tool",
                targetVersion: "2.1.0",
                issuedAt: issuedAt ?? scopeIssuedAt
            ), sampledAt: time)
        }
        func write(status: String, pending: [String], broken: [String] = [], mtime: UInt64? = nil) throws {
            try writeComplianceFixture(ComplianceFixture(
                directory: supportDir,
                appVersion: "4.1.0",
                status: status,
                pendingLabels: pending,
                brokenLabels: broken,
                lastDiscoveryAt: discovered,
                modifiedAt: mtime ?? discovered
            ))
        }
        try write(status: "Pending", pending: ["sample-tool", "another-tool"])
        let detected = PatcherProgressEvidenceV1(result: .observed, observedAt: discovered, stage: .detected)
        #expect(observe(at: discovered + 1) == detected)
        #expect(observe(release: "4.1.0", at: discovered + 1) == .init(result: .unknown))
        #expect(observe(issuedAt: discovered + 1, at: discovered + 2) == .init(result: .unknown))
        #expect(observe(at: discovered - 1) == .init(result: .unknown))
        #expect(observe(at: discovered + 301) == .init(result: .stale, observedAt: discovered))

        try write(status: "Not checked", pending: ["sample-tool"])
        #expect(observe(at: discovered + 1) == .init(result: .unknown))
        try write(status: "Pending", pending: ["another-tool"], broken: ["sample-tool"])
        #expect(observe(at: discovered + 1) == .init(result: .unknown))
        try write(status: "Pending", pending: ["sample-tool"], mtime: discovered - 1)
        #expect(observe(at: discovered + 1) == .init(result: .unknown))

        try write(status: "Pending", pending: ["sample-tool"])
        let complianceURL = supportDir.appendingPathComponent("compliance.json")
        let redirected = scratch.appendingPathComponent("redirected")
        try FileManager.default.moveItem(at: supportDir, to: redirected)
        try FileManager.default.createSymbolicLink(at: supportDir, withDestinationURL: redirected)
        #expect(observe(at: discovered + 1) == .init(result: .unknown))
        try FileManager.default.removeItem(at: supportDir)
        try FileManager.default.moveItem(at: redirected, to: supportDir)
        let hardLink = scratch.appendingPathComponent("linked-compliance.json")
        try FileManager.default.linkItem(at: complianceURL, to: hardLink)
        #expect(observe(at: discovered + 1) == .init(result: .unknown))
        try FileManager.default.removeItem(at: hardLink)
        #expect(observe(at: discovered + 1) == detected)

        // A valid release and source time do not rescue malformed or ambiguous fields.
        let badFields = [
            #""status":"Pending","pendingLabels":["sample-tool",7]"#,
            #""status":"Pending","pendingLabels":["sample-tool"],"pending\u004cabels":["sample-tool"]"#,
            #""status":"Pending","pendingLabels":["sample-tool""#,
        ]
        for fields in badFields {
            let raw = """
            {"appVersion":"4.1.0","lastDiscovery":"\(formatISO8601(discovered))",\(fields)}
            """
            try Data(raw.utf8).write(to: complianceURL)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(discovered))],
                ofItemAtPath: complianceURL.path
            )
            #expect(observe(at: discovered + 1) == .init(result: .unknown))
        }

        try write(status: "Pending", pending: ["sample-tool"])
        let executable = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/MacOS/App Auto-Patch")
        try FileManager.default.removeItem(at: executable)
        #expect(observe(at: discovered + 1) == .init(result: .unknown))
    }

    @Test("enforces installed release and compliance version agreement")
    func enforcesReleaseMatching() {
        let target = PatcherProgressScopeTarget(
            bundleIdentifier: "example.invalid.SampleTool",
            expectedPatcherRelease: "4.0.0.301",
            patcherLabel: "sample-tool",
            targetVersion: "2.1.0",
            issuedAt: scopeIssuedAt
        )
        let currentSampleAt = scopeIssuedAt + 300
        let eventAt = scopeIssuedAt + 120
        let freshCompliance = AppAutoPatchComplianceSnapshot(
            modifiedAt: eventAt,
            helperRunning: true,
            appVersion: "4.0.0 (301)",
            status: "Pending",
            pendingLabels: ["sample-tool"],
            brokenLabels: [],
            lastDiscoveryAt: eventAt
        )
        let wrongBuildApp = AppAutoPatchInstalledAppInfo(
            bundleIdentifier: AppAutoPatchCollectorDefaults.bundleIdentifier,
            shortVersion: "4.0.0",
            buildVersion: "300"
        )
        let matchingApp = AppAutoPatchInstalledAppInfo(
            bundleIdentifier: AppAutoPatchCollectorDefaults.bundleIdentifier,
            shortVersion: "4.0.0",
            buildVersion: "301"
        )
        let mismatchedCompliance = AppAutoPatchComplianceSnapshot(
            modifiedAt: eventAt,
            helperRunning: true,
            appVersion: "4.0.0 (300)",
            status: "Pending",
            pendingLabels: ["sample-tool"],
            brokenLabels: [],
            lastDiscoveryAt: eventAt
        )

        let invalidStates = [
            AppAutoPatchLocalState(installedApp: nil, compliance: freshCompliance, events: []),
            AppAutoPatchLocalState(installedApp: wrongBuildApp, compliance: freshCompliance, events: []),
            AppAutoPatchLocalState(installedApp: matchingApp, compliance: mismatchedCompliance, events: []),
        ]
        for state in invalidStates {
            let collector = AppAutoPatchProgressCollector(
                stateReader: FixtureAppAutoPatchStateReader(state: state),
                complianceFreshnessSeconds: 300,
                maxEvidenceAgeSeconds: 600
            )
            #expect(collector.observeProgress(target: target, sampledAt: currentSampleAt) == .init(result: .unknown))
        }
    }

    @Test("rejects pre-scope history, future-dated events, and mismatched target versions")
    func rejectsUnattributableEvents() {
        let target = PatcherProgressScopeTarget(
            bundleIdentifier: "example.invalid.SampleTool",
            expectedPatcherRelease: "4.0.0.301",
            patcherLabel: "sample-tool",
            targetVersion: "2.1.0",
            issuedAt: scopeIssuedAt
        )
        let matchingApp = AppAutoPatchInstalledAppInfo(
            bundleIdentifier: AppAutoPatchCollectorDefaults.bundleIdentifier,
            shortVersion: "4.0.0",
            buildVersion: "301"
        )
        let currentSampleAt = scopeIssuedAt + 300
        let eventAt = scopeIssuedAt + 120
        let compliantSnapshot = AppAutoPatchComplianceSnapshot(
            modifiedAt: eventAt,
            helperRunning: true,
            appVersion: "4.0.0 (301)",
            status: "Compliant",
            pendingLabels: [],
            brokenLabels: [],
            lastDiscoveryAt: eventAt
        )
        let preScopeSnapshot = AppAutoPatchComplianceSnapshot(
            modifiedAt: eventAt,
            helperRunning: true,
            appVersion: "4.0.0 (301)",
            status: "Compliant",
            pendingLabels: [],
            brokenLabels: [],
            lastDiscoveryAt: scopeIssuedAt - 1
        )
        let unattributableStates = [
            AppAutoPatchLocalState(
                installedApp: matchingApp,
                compliance: preScopeSnapshot,
                events: [
                    AppAutoPatchLabelEvent(
                        label: "sample-tool",
                        stage: .attempted,
                        observedAt: scopeIssuedAt - 10,
                        targetVersion: "2.1.0"
                    ),
                ]
            ),
            AppAutoPatchLocalState(
                installedApp: matchingApp,
                compliance: compliantSnapshot,
                events: [
                    AppAutoPatchLabelEvent(
                        label: "sample-tool",
                        stage: .attempted,
                        observedAt: currentSampleAt + 1,
                        targetVersion: "2.1.0"
                    ),
                ]
            ),
            AppAutoPatchLocalState(
                installedApp: matchingApp,
                compliance: compliantSnapshot,
                events: [
                    AppAutoPatchLabelEvent(
                        label: "sample-tool",
                        stage: .attempted,
                        observedAt: eventAt,
                        targetVersion: "2.0.0"
                    ),
                ]
            ),
        ]

        for state in unattributableStates {
            let collector = AppAutoPatchProgressCollector(
                stateReader: FixtureAppAutoPatchStateReader(state: state),
                complianceFreshnessSeconds: 300,
                maxEvidenceAgeSeconds: 600
            )
            #expect(collector.observeProgress(target: target, sampledAt: currentSampleAt) == .init(result: .unknown))
        }
    }

    @Test("degrades aged events and stopped-helper compliance to stale without leaking a stage")
    func mapsAgedAndStoppedHelperToStale() {
        let target = PatcherProgressScopeTarget(
            bundleIdentifier: "example.invalid.SampleTool",
            expectedPatcherRelease: "4.0.0.301",
            patcherLabel: "sample-tool",
            targetVersion: "2.1.0",
            issuedAt: scopeIssuedAt
        )
        let matchingApp = AppAutoPatchInstalledAppInfo(
            bundleIdentifier: AppAutoPatchCollectorDefaults.bundleIdentifier,
            shortVersion: "4.0.0",
            buildVersion: "301"
        )
        let currentSampleAt = scopeIssuedAt + 300
        let eventAt = scopeIssuedAt + 120
        let runningCompliance = AppAutoPatchComplianceSnapshot(
            modifiedAt: eventAt,
            helperRunning: true,
            appVersion: "4.0.0 (301)",
            status: "Pending",
            pendingLabels: ["sample-tool"],
            brokenLabels: [],
            lastDiscoveryAt: eventAt
        )
        let stoppedCompliance = AppAutoPatchComplianceSnapshot(
            modifiedAt: eventAt,
            helperRunning: false,
            appVersion: "4.0.0 (301)",
            status: "Pending",
            pendingLabels: ["sample-tool"],
            brokenLabels: [],
            lastDiscoveryAt: eventAt
        )

        let agedCollector = AppAutoPatchProgressCollector(
            stateReader: FixtureAppAutoPatchStateReader(state: AppAutoPatchLocalState(
                installedApp: matchingApp,
                compliance: runningCompliance,
                events: []
            )),
            complianceFreshnessSeconds: 600,
            maxEvidenceAgeSeconds: 100
        )
        #expect(
            agedCollector.observeProgress(target: target, sampledAt: currentSampleAt)
                == PatcherProgressEvidenceV1(result: .stale, observedAt: eventAt, stage: nil)
        )

        let stoppedCollector = AppAutoPatchProgressCollector(
            stateReader: FixtureAppAutoPatchStateReader(state: AppAutoPatchLocalState(
                installedApp: matchingApp,
                compliance: stoppedCompliance,
                events: []
            )),
            complianceFreshnessSeconds: 100,
            maxEvidenceAgeSeconds: 600
        )
        #expect(
            stoppedCollector.observeProgress(target: target, sampledAt: currentSampleAt)
                == PatcherProgressEvidenceV1(result: .stale, observedAt: eventAt, stage: nil)
        )

        let runningCollector = AppAutoPatchProgressCollector(
            stateReader: FixtureAppAutoPatchStateReader(state: AppAutoPatchLocalState(
                installedApp: matchingApp,
                compliance: runningCompliance,
                events: []
            )),
            complianceFreshnessSeconds: 100,
            maxEvidenceAgeSeconds: 600
        )
        #expect(
            runningCollector.observeProgress(target: target, sampledAt: currentSampleAt)
                == PatcherProgressEvidenceV1(result: .observed, observedAt: eventAt, stage: .detected)
        )
    }

    @Test("aged compliance distinguishes unresolved helper state from a stopped helper")
    func agedComplianceRequiresKnownHelperState() throws {
        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let appPath = try createAppAutoPatchBundle(in: scratch, shortVersion: "4.1.0", buildVersion: "360")
        let discoveryAt = scopeIssuedAt + 60
        try writeComplianceFixture(ComplianceFixture(
            directory: scratch,
            appVersion: "4.1.0 (360)",
            status: "Pending",
            pendingLabels: ["sample-tool"],
            brokenLabels: [],
            lastDiscoveryAt: discoveryAt,
            modifiedAt: discoveryAt
        ))
        let target = PatcherProgressScopeTarget(
            bundleIdentifier: "example.invalid.SampleTool",
            expectedPatcherRelease: "4.1.0.360",
            patcherLabel: "sample-tool",
            targetVersion: "2.1.0",
            issuedAt: scopeIssuedAt
        )
        func observe(_ paths: [String?], at time: UInt64) -> PatcherProgressEvidenceV1 {
            AppAutoPatchProgressCollector(
                stateReader: DarwinAppAutoPatchStateReader(
                    applicationBundlePath: appPath,
                    supportDirectoryPath: scratch.path,
                    helperRunningProbe: { DarwinAppAutoPatchStateReader.helperRunning(paths) }
                ),
                complianceFreshnessSeconds: 300,
                maxEvidenceAgeSeconds: 1_200
            ).observeProgress(target: target, sampledAt: time)
        }

        let unresolved: [String?] = ["/sbin/launchd", nil, nil]
        #expect(observe(unresolved, at: sampledAt) == .init(result: .unknown))
        #expect(observe([], at: sampledAt) == .init(result: .unknown))
        #expect(observe(["/sbin/launchd"], at: sampledAt) == .init(
            result: .stale, observedAt: discoveryAt
        ))
        #expect(observe(["/Applications/AppAutoPatchRootHelper", nil], at: sampledAt) == .init(result: .unknown))

        let running: [String?] = ["/sbin/launchd", "/Library/PrivilegedHelperTools/AppAutoPatchRootHelper", nil]
        let detected = PatcherProgressEvidenceV1(result: .observed, observedAt: discoveryAt, stage: .detected)
        #expect(observe(running, at: sampledAt) == detected)
        #expect(observe(unresolved, at: discoveryAt + 60) == detected)
    }

    @Test("filesystem reader rejects symlinks and over-bound state files")
    func failsClosedOnSymlinksAndOverBoundFiles() throws {
        let scratch = try makeObservationScratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let appPath = try createAppAutoPatchBundle(in: scratch, shortVersion: "4.0.0", buildVersion: "301")
        let supportDir = scratch.appendingPathComponent("AppAutoPatch", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)

        let realCompliance = scratch.appendingPathComponent("outside-compliance.json")
        let complianceJSON = """
        {"appVersion":"4.0.0 (301)","status":"Pending",\
        "pendingLabels":["sample-tool"],"lastDiscovery":"\(formatISO8601(scopeIssuedAt + 60))"}
        """
        try Data(complianceJSON.utf8).write(to: realCompliance)
        let linkedCompliance = supportDir.appendingPathComponent("compliance.json")
        try FileManager.default.createSymbolicLink(
            atPath: linkedCompliance.path,
            withDestinationPath: realCompliance.path
        )

        let fileByteLimit = 4096
        let reader = DarwinAppAutoPatchStateReader(
            applicationBundlePath: appPath,
            supportDirectoryPath: supportDir.path,
            helperRunningProbe: { true },
            maximumFileBytes: fileByteLimit,
            maximumReceiptLines: 2
        )
        #expect(reader.read(expectedRelease: "4.0.0-301").compliance == nil)

        try FileManager.default.removeItem(at: linkedCompliance)
        var complianceData = Data(complianceJSON.utf8)
        complianceData.append(Data(repeating: 0x20, count: fileByteLimit - complianceData.count))
        try complianceData.write(to: linkedCompliance)
        try #require(reader.read(expectedRelease: "4.0.0-301").compliance?.pendingLabels == ["sample-tool"])
        complianceData.append(0x20)
        try complianceData.write(to: linkedCompliance)
        #expect(reader.read(expectedRelease: "4.0.0-301").compliance == nil)

        try Data(complianceJSON.utf8).write(to: linkedCompliance)
        let receiptLine = """
        {"label":"sample-tool","status":"success",\
        "version":"2.1.0","timestamp":"\(formatISO8601(scopeIssuedAt + 90))"}
        """
        let receipts = supportDir.appendingPathComponent("receipts.jsonl")
        try Data("\(receiptLine)\n\(receiptLine)".utf8).write(to: receipts)
        let event = AppAutoPatchLabelEvent(
            label: "sample-tool", stage: .attempted, observedAt: scopeIssuedAt + 90, targetVersion: "2.1.0"
        )
        try #require(reader.read(expectedRelease: "4.0.0-301").events == [event, event])
        let overLineReceipts = Array(repeating: receiptLine, count: 4).joined(separator: "\n")
        try Data(overLineReceipts.utf8).write(to: receipts)
        #expect(reader.read(expectedRelease: "4.0.0-301").events.isEmpty)
    }
}

struct ComplianceFixture {
    let directory: URL
    let appVersion: String
    let status: String
    let pendingLabels: [String]
    let brokenLabels: [String]
    let lastDiscoveryAt: UInt64
    let modifiedAt: UInt64
}

func makeObservationScratchDirectory() throws -> URL {
    // The collector rejects symlinks in every path component. Use the physical
    // scratch root, not a temporary URL that may spell it through /tmp or /var.
    let url = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        .appendingPathComponent("brewmdm-app-observation-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    return url
}

func createAppAutoPatchBundle(
    in directory: URL,
    shortVersion: String,
    buildVersion: String
) throws -> String {
    let appURL = directory.appendingPathComponent("App Auto-Patch.app", isDirectory: true)
    let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
    try writeObservationPlist(
        [
            "CFBundleIdentifier": AppAutoPatchCollectorDefaults.bundleIdentifier,
            "CFBundleShortVersionString": shortVersion,
            "CFBundleVersion": buildVersion,
        ],
        to: contentsURL.appendingPathComponent("Info.plist")
    )
    let executableDirectory = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: executableDirectory, withIntermediateDirectories: false)
    let executable = executableDirectory.appendingPathComponent("App Auto-Patch")
    try Data("fixture, never executed".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    return appURL.path
}

private func writeObservationPlist(_ dictionary: [String: Any], to url: URL) throws {
    let data = try PropertyListSerialization.data(
        fromPropertyList: dictionary,
        format: .xml,
        options: 0
    )
    try data.write(to: url)
}

func writeComplianceFixture(_ fixture: ComplianceFixture) throws {
    let fileURL = fixture.directory.appendingPathComponent("compliance.json")
    let payload: [String: Any] = [
        "appVersion": fixture.appVersion,
        "status": fixture.status,
        "pendingLabels": fixture.pendingLabels,
        "brokenLabels": fixture.brokenLabels,
        "lastDiscovery": formatISO8601(fixture.lastDiscoveryAt),
    ]
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    try data.write(to: fileURL)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: TimeInterval(fixture.modifiedAt))],
        ofItemAtPath: fileURL.path
    )
}

private func formatISO8601(_ seconds: UInt64) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
}

private struct FixtureProcessRunner: AppObservationProcessRunning {
    let result: AppObservationProcessResult?
    var paths: [Int32: String] = [:]

    func executablePath(forPID pid: Int32) -> String? {
        paths[pid]
    }

    func run(
        executablePath _: String,
        arguments _: [String],
        maximumBytes _: Int,
        timeout _: TimeInterval
    ) -> AppObservationProcessResult? {
        result
    }
}

private struct FixtureAppAutoPatchStateReader: AppAutoPatchStateReading {
    let state: AppAutoPatchLocalState

    func read(expectedRelease _: String) -> AppAutoPatchLocalState {
        state
    }
}
