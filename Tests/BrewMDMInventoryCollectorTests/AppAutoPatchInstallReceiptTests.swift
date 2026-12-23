import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMInventoryCollector

@Suite("App Auto-Patch 4.1.0 install receipts")
struct AppAutoPatchInstallReceiptTests {
    private let sampledAt: UInt64 = 1_797_140_600
    private let scopeIssuedAt: UInt64 = 1_797_140_000

    @Test("reads the newest 4.1.0 install receipt of the scoped label")
    func readsInstallReceipts() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        let discovered = scopeIssuedAt + 60
        let detected = PatcherProgressEvidenceV1(result: .observed, observedAt: discovered, stage: .detected)
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: discovered)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == detected)

        // An install that began after the check, and failed.
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 120).json", status: "failure")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(
            result: .observed, observedAt: scopeIssuedAt + 120, stage: .failed
        ))
        // Another label, a name without a time and a deferral record are not this label's installs.
        try fixture.writeReceipt("sample-tool_beta_\(scopeIssuedAt + 200).json", status: "success")
        try fixture.writeReceipt("sample-tool_latest.json", status: "success")
        try fixture.writeReceipt("other-tool_\(scopeIssuedAt + 200).json", status: "success")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt).stage == .failed)
        // A later install that ran to its end is an attempt. Only inventory shows the version.
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 180).json", status: "success")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(
            result: .observed, observedAt: scopeIssuedAt + 180, stage: .attempted
        ))
        // The next check found the update still waiting.
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 240)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(
            result: .observed, observedAt: scopeIssuedAt + 240, stage: .detected
        ))
        // The next check failed, so the earlier install says nothing about now.
        try fixture.writeCompliance(pending: [], broken: ["sample-tool"], discovered: scopeIssuedAt + 300)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(result: .unknown))
    }

    @Test("an install receipt from before the scope, or a skipped install, proves nothing")
    func ignoresReceiptsOutsideTheScope() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        let discovered = scopeIssuedAt + 60
        let detected = PatcherProgressEvidenceV1(result: .observed, observedAt: discovered, stage: .detected)
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: discovered)
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt - 1).json", status: "failure")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == detected)
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 120).json", status: "skipped")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == detected)
        try fixture.writeReceipt("sample-tool_\(sampledAt + 60).json", status: "failure")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(result: .unknown))
    }

    @Test("an install receipt for another version says nothing about the scoped version")
    func ignoresReceiptsForAnotherVersion() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 60)
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 120).json", status: "failure", targetVersion: "2.0.0")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(
            result: .observed, observedAt: scopeIssuedAt + 60, stage: .detected
        ))
        // The scoped version's own receipt counts, also when another version was tried after it.
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 90).json", status: "failure")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(
            result: .observed, observedAt: scopeIssuedAt + 90, stage: .failed
        ))
        // App Auto-Patch leaves the version out when it does not know it.
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 150).json", status: "failure", targetVersion: nil)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(result: .unknown))
    }

    @Test("an install receipt that cannot be trusted or read gives unknown")
    func refusesUnreadableReceipts() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        let unknown = PatcherProgressEvidenceV1(result: .unknown)
        let detected = PatcherProgressEvidenceV1(result: .observed, observedAt: scopeIssuedAt + 60, stage: .detected)
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 60)
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 90).json", status: "failure")
        let name = "sample-tool_\(scopeIssuedAt + 120).json"
        let receipt = fixture.receipts.appendingPathComponent(name)

        try fixture.writeReceipt(name, status: "failure")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt).stage == .failed)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt, owner: getuid() + 1) == unknown)

        let malformed = [
            #"{"targetVersion":"2.1.0","status":"failure""#,
            #"["failure"]"#,
            #"{"targetVersion":"2.1.0","status":"finished"}"#,
            #"{"targetVersion":"2.1.0","outcome":"failure"}"#,
            #"{"targetVersion":21,"status":"failure"}"#,
            #"{"targetVersion":"2.1.0","status":"failure","status":"failure"}"#,
            #"{"targetVersion":"2.1.0","status":"failure","log":""# + String(repeating: "x", count: InstallReceiptFixture.maximumFileBytes) + #""}"#,
        ]
        for body in malformed {
            try Data(body.utf8).write(to: receipt)
            #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == unknown)
        }

        let outside = fixture.scratch.appendingPathComponent("outside.json")
        try fixture.writeReceipt(name, status: "failure")
        try FileManager.default.moveItem(at: receipt, to: outside)
        try FileManager.default.createSymbolicLink(at: receipt, withDestinationURL: outside)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == unknown)

        // Without a directory to trust there is no receipt, and the check still stands.
        try FileManager.default.removeItem(at: receipt)
        let moved = fixture.scratch.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: fixture.receipts, to: moved)
        try FileManager.default.createSymbolicLink(at: fixture.receipts, withDestinationURL: moved)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == detected)
    }

    @Test("a deferral says a pending update was deferred, and never replaces an install receipt")
    func reportsDeferrals() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        func observed(_ stage: PatcherProgressStageV1, _ offset: UInt64) -> PatcherProgressEvidenceV1 {
            .init(result: .observed, observedAt: scopeIssuedAt + offset, stage: stage)
        }
        func observe() -> PatcherProgressEvidenceV1 { fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) }
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 60)
        // A deferral from before the last check is older news than the check.
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 30).json", eventType: "userDeferred")
        #expect(observe() == observed(.detected, 60))
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 90).json", eventType: "userDeferred")
        #expect(observe() == observed(.deferred, 90))
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 100).json", eventType: "focusSuppressed")
        #expect(observe() == observed(.deferred, 100))
        // The newest entry of the history decides, and another label's or a later one is not it.
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 110).json", eventType: "installationStarted")
        try fixture.writeDeferral("sample-tool_beta_\(scopeIssuedAt + 120).json", eventType: "userDeferred")
        try fixture.writeDeferral("sample-tool_\(sampledAt + 60).json", eventType: "userDeferred")
        #expect(observe() == observed(.detected, 60))
        // An install receipt stands, also against a later deferral.
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 130).json", status: "failure")
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 140).json", eventType: "userDeferred")
        #expect(observe() == observed(.failed, 130))
        // Without a pending update a deferral says nothing.
        try fixture.writeCompliance(pending: [], discovered: scopeIssuedAt + 300)
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 330).json", eventType: "userDeferred")
        #expect(observe() == observed(.failed, 130))
    }

    @Test("records named with a fraction of a second count, and the later of two in one second decides")
    func readsFractionalRecordTimes() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        func observed(_ stage: PatcherProgressStageV1, _ offset: UInt64) -> PatcherProgressEvidenceV1 {
            .init(result: .observed, observedAt: scopeIssuedAt + offset, stage: stage)
        }
        func observe() -> PatcherProgressEvidenceV1 { fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) }
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 60)
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 90).2353559.json", eventType: "userDeferred")
        #expect(observe() == observed(.deferred, 90))
        // .1 is later than .0999999, although it has fewer digits.
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 100).0999999.json", eventType: "installationStarted")
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 100).1.json", eventType: "userDeferred")
        #expect(observe() == observed(.deferred, 100))
        try fixture.writeDeferral("sample-tool_\(scopeIssuedAt + 100).15.json", eventType: "installationStarted")
        #expect(observe() == observed(.detected, 60))
        // Names that hold no such time are not this label's records.
        for time in ["\(scopeIssuedAt + 110).", ".5", "\(scopeIssuedAt + 110).5.1", "\(scopeIssuedAt + 110).5e1", "-1.5"] {
            try fixture.writeDeferral("sample-tool_\(time).json", eventType: "userDeferred")
        }
        #expect(observe() == observed(.detected, 60))
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 130).6480641.json", status: "failure")
        #expect(observe() == observed(.failed, 130))
    }

    @Test("receipts in a folder that another account owns leave the title unknown")
    func refusesAFolderOfAnotherOwner() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 60)
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt).stage == .detected)
        // The folder is empty, so only its owner can make the difference.
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt, owner: getuid() + 1) == .init(result: .unknown))
    }

    @Test("more receipts than the reader lists leave the title unknown")
    func refusesAnOversizedDirectory() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 60)
        try fixture.writeReceipt("sample-tool_\(scopeIssuedAt + 120).json", status: "failure")
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt).stage == .failed)
        for index in 0 ..< 4_100 {
            try Data().write(to: fixture.receipts.appendingPathComponent("other-tool_\(index).json"))
        }
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(result: .unknown))
    }

    @Test("a refused receipts folder is logged with its reason")
    func logsARefusedFolder() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        let logged = Mutex<[String]>([])
        func latest(owner: uid_t) -> AppAutoPatchInstallRecord? {
            AppAutoPatchInstallReceipts(
                directoryPath: fixture.receipts.path, maximumFileBytes: InstallReceiptFixture.maximumFileBytes,
                owner: owner, log: { refusal in logged.withLock { $0.append(refusal.rawValue) } }
            ).latest(label: "sample-tool", targetVersion: "2.1.0")
        }

        #expect(latest(owner: getuid()) == nil)
        #expect(logged.withLock { $0 }.isEmpty)
        #expect(latest(owner: getuid() + 1) == .undated)
        for index in 0 ..< 4_100 {
            try Data().write(to: fixture.receipts.appendingPathComponent("other-tool_\(index).json"))
        }
        #expect(latest(owner: getuid()) == .undated)
        #expect(logged.withLock { $0 } == ["unexpected-owner", "too-many-entries"])
    }

    @Test("a download that was cut off leaves the update detected")
    func keepsAnInterruptedDownloadDetected() throws {
        let fixture = try InstallReceiptFixture()
        defer { fixture.remove() }
        try fixture.writeCompliance(pending: ["sample-tool"], discovered: scopeIssuedAt + 60)
        let staging = fixture.support.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try Data("cut off".utf8).write(to: staging.appendingPathComponent("sample-tool.dmg.partial"))
        try Data("2.1.0".utf8).write(to: staging.appendingPathComponent("sample-tool.version"))
        #expect(fixture.observe(issuedAt: scopeIssuedAt, at: sampledAt) == .init(
            result: .observed, observedAt: scopeIssuedAt + 60, stage: .detected
        ))
    }
}

/// A Mac with App Auto-Patch 4.1.0. The published description of its files
/// (appautopatch.app/operations/files-and-folders) gives each receipt's name,
/// `<label>_<Unix time>.json`. The members are those of `PatchingReceipt` in
/// AppAutoPatch-4.1.0-160.pkg (SHA-256 2849312de5ef1963adbc2245355f19f05bc2883c21ea6fe92f742e964772c7fa),
/// which its `ReceiptManager` writes with `JSONEncoder`, pretty-printed and with
/// ISO 8601 dates. The values are made up.
private struct InstallReceiptFixture {
    static let maximumFileBytes = 4096
    let scratch: URL
    let appPath: String
    let support: URL
    let receipts: URL

    init() throws {
        scratch = try makeObservationScratchDirectory()
        appPath = try createAppAutoPatchBundle(in: scratch, shortVersion: "4.1.0", buildVersion: "160")
        support = scratch.appendingPathComponent("AppAutoPatch", isDirectory: true)
        receipts = support.appendingPathComponent("receipts", isDirectory: true)
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: scratch) }

    func writeCompliance(pending: [String], broken: [String] = [], discovered: UInt64) throws {
        try writeComplianceFixture(ComplianceFixture(
            directory: support, appVersion: "4.1.0", status: pending.isEmpty ? "Compliant" : "Pending",
            pendingLabels: pending, brokenLabels: broken, lastDiscoveryAt: discovered, modifiedAt: discovered
        ))
    }

    func writeReceipt(_ name: String, status: String, targetVersion: String? = "2.1.0") throws {
        let time = name.split(separator: "_").last.flatMap { Double($0.dropLast(".json".count)) } ?? 0
        let written = Date(timeIntervalSince1970: time).formatted(.iso8601)
        let target = targetVersion.map { #","# + "\n" + #"  "targetVersion" : "\#($0)""# } ?? ""
        let body = """
        {
          "id" : "6F1C1B0E-2B7A-4C55-9E57-0D5B6A3F1C22",
          "label" : "sample-tool",
          "appName" : "sample-tool",
          "version" : "2.0.0",
          "installomatorExitCode" : \(status == "failure" ? 1 : 0),
          "timestamp" : "\(written)",
          "status" : "\(status)",
          "usedStagedInstaller" : false\(target)
        }
        """
        try Data(body.utf8).write(to: receipts.appendingPathComponent(name))
    }

    /// The members are those of a file that 4.1.0 (160) wrote on a Mac. Their
    /// order there differs from file to file.
    func writeDeferral(_ name: String, eventType: String) throws {
        let history = support.appendingPathComponent("deferral-events", isDirectory: true)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let time = name.split(separator: "_").last.flatMap { Double($0.dropLast(".json".count)) } ?? 0
        let body = """
        {
          "id" : "0B8E6C1A-7D21-4C0B-9E3A-2F4B5C6D7E8F",
          "label" : "sample-tool",
          "escalation" : {
            "normal" : {

            }
          },
          "appName" : "sample-tool",
          "eventType" : "\(eventType)",
          "timestamp" : "\(Date(timeIntervalSince1970: time).formatted(.iso8601))",
          "deferralMinutes" : 60
        }
        """
        try Data(body.utf8).write(to: history.appendingPathComponent(name))
    }

    func observe(issuedAt: UInt64, at time: UInt64, owner: uid_t = getuid()) -> PatcherProgressEvidenceV1 {
        AppAutoPatchProgressCollector(
            stateReader: DarwinAppAutoPatchStateReader(
                applicationBundlePath: appPath, supportDirectoryPath: support.path, helperRunningProbe: { nil },
                maximumFileBytes: Self.maximumFileBytes, receiptOwner: owner
            ),
            complianceFreshnessSeconds: 1_200,
            maxEvidenceAgeSeconds: 1_200
        ).observationPass().observeProgress(
            target: PatcherProgressScopeTarget(
                bundleIdentifier: "example.invalid.SampleTool", expectedPatcherRelease: "4.1.0-160",
                patcherLabel: "sample-tool", targetVersion: "2.1.0", issuedAt: issuedAt
            ),
            sampledAt: time
        )
    }
}
