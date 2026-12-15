import BrewMDMProtocol
import CoreFoundation
import Darwin
import Foundation

/// Fixed defaults for reading App Auto-Patch 4 (`xyz.techitout.appAutoPatch`) state.
public enum AppAutoPatchCollectorDefaults {
    public static let bundleIdentifier = "xyz.techitout.appAutoPatch"
    public static let applicationBundlePath = "/Applications/App Auto-Patch.app"
    public static let supportDirectoryPath = "/Library/Application Support/AppAutoPatch"
    public static let helperProcessName = "AppAutoPatchRootHelper"
    public static let complianceFreshnessSeconds: UInt64 = 7_200
    public static let defaultMaxEvidenceAgeSeconds: UInt64 = 3_600
    public static let maximumStateFileBytes = 256 * 1024
    public static let maximumDeferralFiles = 64
    public static let maximumDirectoryEntries = 4_096
    public static let maximumReceiptLines = 256
}

public struct PatcherProgressScopeTarget: Equatable, Sendable {
    public let bundleIdentifier: String
    public let expectedPatcherRelease: String
    public let patcherLabel: String
    public let targetVersion: String
    public let issuedAt: UInt64

    public init(
        bundleIdentifier: String,
        expectedPatcherRelease: String,
        patcherLabel: String,
        targetVersion: String,
        issuedAt: UInt64
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.expectedPatcherRelease = expectedPatcherRelease
        self.patcherLabel = patcherLabel
        self.targetVersion = targetVersion
        self.issuedAt = issuedAt
    }
}

/// Read-only observer for one scoped App Auto-Patch 4 title's progress.
public protocol AppAutoPatchProgressObserving: Sendable {
    func observeProgress(
        target: PatcherProgressScopeTarget,
        sampledAt: UInt64
    ) -> PatcherProgressEvidenceV1
}

package struct AppAutoPatchInstalledAppInfo: Equatable, Sendable {
    package let bundleIdentifier: String
    package let shortVersion: String
    package let buildVersion: String?

    package init(bundleIdentifier: String, shortVersion: String, buildVersion: String?) {
        self.bundleIdentifier = bundleIdentifier
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
    }

    // The versioned 4.1.0 stable package reports only the short version in
    // compliance.json. The 4.0.0 release and early 4.1.0 betas include the build.
    fileprivate var usesShortComplianceVersion: Bool {
        shortVersion == "4.1.0" && buildVersion == "160"
    }
}

package struct AppAutoPatchComplianceSnapshot: Equatable, Sendable {
    package let modifiedAt: UInt64
    package let helperRunning: Bool?
    package let appVersion: String?
    package let status: String?
    package let pendingLabels: [String]
    package let brokenLabels: [String]
    package let lastDiscoveryAt: UInt64?

    package init(
        modifiedAt: UInt64,
        helperRunning: Bool?,
        appVersion: String?,
        status: String?,
        pendingLabels: [String],
        brokenLabels: [String],
        lastDiscoveryAt: UInt64?
    ) {
        self.modifiedAt = modifiedAt
        self.helperRunning = helperRunning
        self.appVersion = appVersion
        self.status = status
        self.pendingLabels = pendingLabels
        self.brokenLabels = brokenLabels
        self.lastDiscoveryAt = lastDiscoveryAt
    }
}

package struct AppAutoPatchLabelEvent: Equatable, Sendable {
    package let label: String
    package let stage: PatcherProgressStageV1
    package let observedAt: UInt64
    package let targetVersion: String?

    package init(
        label: String,
        stage: PatcherProgressStageV1,
        observedAt: UInt64,
        targetVersion: String? = nil
    ) {
        self.label = label
        self.stage = stage
        self.observedAt = observedAt
        self.targetVersion = targetVersion
    }
}

package struct AppAutoPatchLocalState: Equatable, Sendable {
    package let installedApp: AppAutoPatchInstalledAppInfo?
    package let compliance: AppAutoPatchComplianceSnapshot?
    package let events: [AppAutoPatchLabelEvent]

    package init(
        installedApp: AppAutoPatchInstalledAppInfo?,
        compliance: AppAutoPatchComplianceSnapshot?,
        events: [AppAutoPatchLabelEvent]
    ) {
        self.installedApp = installedApp
        self.compliance = compliance
        self.events = events
    }
}

package protocol AppAutoPatchStateReading: Sendable {
    func read() -> AppAutoPatchLocalState
}

package enum AppAutoPatchReleaseMatcher {
    /// Checks the installed bundle against the exact release and checks that
    /// the compliance file reports a version consistent with it.
    package static func matches(
        expectedRelease: String,
        installedApp: AppAutoPatchInstalledAppInfo?,
        complianceVersion: String?
    ) -> Bool {
        guard !expectedRelease.isEmpty,
              let installedApp,
              installedApp.bundleIdentifier == AppAutoPatchCollectorDefaults.bundleIdentifier,
              !installedApp.shortVersion.isEmpty,
              let complianceVersion,
              matchesInstalled(
                  expectedRelease: expectedRelease,
                  shortVersion: installedApp.shortVersion,
                  buildVersion: installedApp.buildVersion
              )
        else {
            return false
        }
        if installedApp.usesShortComplianceVersion {
            return complianceVersion == installedApp.shortVersion
        }
        return matchesComplianceVersion(expectedRelease: expectedRelease, raw: complianceVersion)
    }

    private static func matchesInstalled(
        expectedRelease: String,
        shortVersion: String,
        buildVersion: String?
    ) -> Bool {
        var accepted: Set<String> = [shortVersion]
        if let buildVersion, !buildVersion.isEmpty {
            accepted.insert("\(shortVersion).\(buildVersion)")
            accepted.insert("\(shortVersion)-\(buildVersion)")
            accepted.insert("\(shortVersion)+\(buildVersion)")
        }
        return accepted.contains(expectedRelease)
    }

    private static func matchesComplianceVersion(
        expectedRelease: String,
        raw: String
    ) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed == expectedRelease { return true }
        if let openParen = trimmed.firstIndex(of: "("),
           trimmed.hasSuffix(")")
        {
            let shortPart = trimmed[..<openParen].trimmingCharacters(in: .whitespaces)
            let buildStart = trimmed.index(after: openParen)
            let buildEnd = trimmed.index(before: trimmed.endIndex)
            let buildPart = trimmed[buildStart ..< buildEnd].trimmingCharacters(in: .whitespaces)
            guard !shortPart.isEmpty, !buildPart.isEmpty else { return false }
            return matchesInstalled(
                expectedRelease: expectedRelease,
                shortVersion: shortPart,
                buildVersion: buildPart
            )
        }
        return false
    }
}

/// Evaluates bounded App Auto-Patch 4 local state into one strict protocol
/// `PatcherProgressEvidenceV1`. Never infers installation, verification, or
/// withdrawal; missing, stale, unattributable, or conflicting evidence stays
/// `.stale` or `.unknown`.
public struct AppAutoPatchProgressCollector: AppAutoPatchProgressObserving {
    private let stateReader: any AppAutoPatchStateReading
    private let complianceFreshnessSeconds: UInt64
    private let maxEvidenceAgeSeconds: UInt64

    public init() {
        self.init(
            stateReader: DarwinAppAutoPatchStateReader(),
            complianceFreshnessSeconds: AppAutoPatchCollectorDefaults.complianceFreshnessSeconds,
            maxEvidenceAgeSeconds: AppAutoPatchCollectorDefaults.defaultMaxEvidenceAgeSeconds
        )
    }

    package init(
        stateReader: any AppAutoPatchStateReading,
        complianceFreshnessSeconds: UInt64 = AppAutoPatchCollectorDefaults.complianceFreshnessSeconds,
        maxEvidenceAgeSeconds: UInt64 = AppAutoPatchCollectorDefaults.defaultMaxEvidenceAgeSeconds
    ) {
        self.stateReader = stateReader
        self.complianceFreshnessSeconds = complianceFreshnessSeconds
        self.maxEvidenceAgeSeconds = maxEvidenceAgeSeconds
    }

    public func observeProgress(
        target: PatcherProgressScopeTarget,
        sampledAt: UInt64
    ) -> PatcherProgressEvidenceV1 {
        guard !target.patcherLabel.isEmpty,
              sampledAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds),
              sampledAt >= target.issuedAt
        else {
            return PatcherProgressEvidenceV1(result: .unknown)
        }

        let state = stateReader.read()
        guard let compliance = state.compliance,
              AppAutoPatchReleaseMatcher.matches(
                  expectedRelease: target.expectedPatcherRelease,
                  installedApp: state.installedApp,
                  complianceVersion: compliance.appVersion
              ),
              compliance.modifiedAt <= sampledAt
        else {
            return PatcherProgressEvidenceV1(result: .unknown)
        }

        let complianceAge = sampledAt - compliance.modifiedAt
        let complianceIsCurrent = complianceAge < complianceFreshnessSeconds || compliance.helperRunning == true
        if !complianceIsCurrent {
            // Aged compliance needs a known helper state; fresh compliance stands on its own.
            guard compliance.helperRunning == false else { return PatcherProgressEvidenceV1(result: .unknown) }
            return staleEvidenceWhenComplianceStopped(
                target: target,
                compliance: compliance,
                events: state.events,
                sampledAt: sampledAt
            )
        }

        guard let candidates = collectCandidates(
            target: target,
            compliance: compliance,
            events: state.events,
            sampledAt: sampledAt
        ), !candidates.isEmpty,
              let newestObservedAt = candidates.map(\.observedAt).max()
        else {
            return PatcherProgressEvidenceV1(result: .unknown)
        }

        let stagesAtNewest = Set(
            candidates.filter { $0.observedAt == newestObservedAt }.map(\.stage)
        )
        guard stagesAtNewest.count == 1, let winningStage = stagesAtNewest.first else {
            return PatcherProgressEvidenceV1(result: .unknown)
        }
        if sampledAt - newestObservedAt > maxEvidenceAgeSeconds {
            return PatcherProgressEvidenceV1(result: .stale, observedAt: newestObservedAt, stage: nil)
        }
        return PatcherProgressEvidenceV1(
            result: .observed,
            observedAt: newestObservedAt,
            stage: winningStage
        )
    }

    private struct StageCandidate {
        let stage: PatcherProgressStageV1
        let observedAt: UInt64
    }

    private func collectCandidates(
        target: PatcherProgressScopeTarget,
        compliance: AppAutoPatchComplianceSnapshot,
        events: [AppAutoPatchLabelEvent],
        sampledAt: UInt64
    ) -> [StageCandidate]? {
        var candidates: [StageCandidate] = []
        if let discoveryAt = compliance.lastDiscoveryAt {
            guard discoveryAt <= sampledAt else { return nil }
            if discoveryAt >= target.issuedAt {
                if compliance.pendingLabels.contains(target.patcherLabel) {
                    candidates.append(StageCandidate(stage: .detected, observedAt: discoveryAt))
                }
                if compliance.brokenLabels.contains(target.patcherLabel) {
                    candidates.append(StageCandidate(stage: .failed, observedAt: discoveryAt))
                }
            }
        }
        for event in events where event.label == target.patcherLabel {
            if let version = event.targetVersion, version != target.targetVersion {
                continue
            }
            guard event.observedAt <= sampledAt else { return nil }
            guard event.observedAt >= target.issuedAt else { continue }
            candidates.append(StageCandidate(stage: event.stage, observedAt: event.observedAt))
        }
        return candidates
    }

    private func staleEvidenceWhenComplianceStopped(
        target: PatcherProgressScopeTarget,
        compliance: AppAutoPatchComplianceSnapshot,
        events: [AppAutoPatchLabelEvent],
        sampledAt: UInt64
    ) -> PatcherProgressEvidenceV1 {
        guard let candidates = collectCandidates(
            target: target,
            compliance: compliance,
            events: events,
            sampledAt: sampledAt
        ), let latestObservedAt = candidates.map(\.observedAt).max() else {
            return PatcherProgressEvidenceV1(result: .unknown)
        }
        return PatcherProgressEvidenceV1(result: .stale, observedAt: latestObservedAt, stage: nil)
    }
}

/// Strictly read-only, bounded macOS filesystem reader for App Auto-Patch 4
/// (`/Applications/App Auto-Patch.app` and `/Library/Application Support/AppAutoPatch`).
/// Never follows symlinks, never modifies files, and never executes App Auto-Patch
/// or Installomator.
package struct DarwinAppAutoPatchStateReader: AppAutoPatchStateReading {
    private static let psExecutablePath = "/bin/ps"

    private let applicationBundlePath: String
    private let supportDirectoryPath: String
    private let helperRunningProbe: @Sendable () -> Bool?
    private let maximumFileBytes: Int
    private let maximumDeferralFiles: Int
    private let maximumReceiptLines: Int

    package init(
        applicationBundlePath: String = AppAutoPatchCollectorDefaults.applicationBundlePath,
        supportDirectoryPath: String = AppAutoPatchCollectorDefaults.supportDirectoryPath,
        helperRunningProbe: (@Sendable () -> Bool?)? = nil,
        maximumFileBytes: Int = AppAutoPatchCollectorDefaults.maximumStateFileBytes,
        maximumDeferralFiles: Int = AppAutoPatchCollectorDefaults.maximumDeferralFiles,
        maximumReceiptLines: Int = AppAutoPatchCollectorDefaults.maximumReceiptLines
    ) {
        self.applicationBundlePath = applicationBundlePath
        self.supportDirectoryPath = supportDirectoryPath
        self.helperRunningProbe = helperRunningProbe ?? { Self.defaultHelperRunningProbe() }
        self.maximumFileBytes = maximumFileBytes
        self.maximumDeferralFiles = maximumDeferralFiles
        self.maximumReceiptLines = maximumReceiptLines
    }

    package func read() -> AppAutoPatchLocalState {
        let installedApp = readInstalledApp()
        let compliance = readCompliance()
        // For stable 4.1.0, only the compliance fields have a documented wire shape.
        // Do not promote the legacy auxiliary file decoders to evidence for this release.
        if installedApp?.usesShortComplianceVersion == true {
            return AppAutoPatchLocalState(installedApp: installedApp, compliance: compliance, events: [])
        }
        var events: [AppAutoPatchLabelEvent] = []
        events.append(contentsOf: readReceipts())
        events.append(contentsOf: readDeferralEvents())
        events.append(contentsOf: readStagingState())
        return AppAutoPatchLocalState(
            installedApp: installedApp,
            compliance: compliance,
            events: events
        )
    }

    private func readInstalledApp() -> AppAutoPatchInstalledAppInfo? {
        let plistPath = "\(applicationBundlePath)/Contents/Info.plist"
        guard case .file(let data, _) = BoundedRegularFileReader.read(
            atPath: plistPath,
            maximumBytes: maximumFileBytes
        ),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              let shortVersion = plist["CFBundleShortVersionString"] as? String,
              !bundleID.isEmpty,
              !shortVersion.isEmpty
        else {
            return nil
        }
        let buildVersion = (plist["CFBundleVersion"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        }
        return AppAutoPatchInstalledAppInfo(
            bundleIdentifier: bundleID,
            shortVersion: shortVersion,
            buildVersion: buildVersion
        )
    }

    private func readCompliance() -> AppAutoPatchComplianceSnapshot? {
        let compliancePath = "\(supportDirectoryPath)/compliance.json"
        guard case .file(let data, let modifiedAt) = BoundedRegularFileReader.read(
            atPath: compliancePath,
            maximumBytes: maximumFileBytes
        ),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Self.validOptionalStringArray(object["pendingLabels"]),
              Self.validOptionalStringArray(object["brokenLabels"])
        else {
            return nil
        }
        let pendingLabels = (object["pendingLabels"] as? [String]) ?? []
        let brokenLabels = (object["brokenLabels"] as? [String]) ?? []
        let lastDiscoveryAt: UInt64?
        if let rawDiscovery = object["lastDiscovery"] {
            guard let text = rawDiscovery as? String,
                  let parsed = Self.parseTimestamp(text)
            else {
                return nil
            }
            lastDiscoveryAt = parsed
        } else {
            lastDiscoveryAt = nil
        }
        return AppAutoPatchComplianceSnapshot(
            modifiedAt: modifiedAt,
            helperRunning: helperRunningProbe(),
            appVersion: object["appVersion"] as? String,
            status: object["status"] as? String,
            pendingLabels: pendingLabels,
            brokenLabels: brokenLabels,
            lastDiscoveryAt: lastDiscoveryAt
        )
    }

    private func readReceipts() -> [AppAutoPatchLabelEvent] {
        let receiptsPath = "\(supportDirectoryPath)/receipts.jsonl"
        guard case .file(let data, _) = BoundedRegularFileReader.read(
            atPath: receiptsPath,
            maximumBytes: maximumFileBytes
        ),
              let content = String(data: data, encoding: .utf8)
        else {
            return []
        }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count <= maximumReceiptLines else { return [] }
        return lines.compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(
                with: Data(line.utf8)
            ) as? [String: Any] else {
                return nil
            }
            return Self.parseReceiptEvent(object)
        }
    }

    private func readDeferralEvents() -> [AppAutoPatchLabelEvent] {
        let directoryPath = "\(supportDirectoryPath)/deferral-events"
        let files = Self.boundedRegularJSONFiles(
            inDirectory: directoryPath,
            maximumFiles: maximumDeferralFiles
        )
        var events: [AppAutoPatchLabelEvent] = []
        for filePath in files {
            guard case .file(let data, _) = BoundedRegularFileReader.read(
                atPath: filePath,
                maximumBytes: maximumFileBytes
            ),
                  let raw = try? JSONSerialization.jsonObject(with: data)
            else {
                continue
            }
            let records: [[String: Any]]
            if let single = raw as? [String: Any] {
                records = [single]
            } else if let list = raw as? [[String: Any]], list.count <= maximumReceiptLines {
                records = list
            } else {
                continue
            }
            for record in records {
                events.append(contentsOf: Self.parseDeferralRecord(record))
            }
        }
        return events
    }

    private func readStagingState() -> [AppAutoPatchLabelEvent] {
        let stagingPath = "\(supportDirectoryPath)/state/staging.json"
        guard case .file(let data, _) = BoundedRegularFileReader.read(
            atPath: stagingPath,
            maximumBytes: maximumFileBytes
        ),
              let raw = try? JSONSerialization.jsonObject(with: data)
        else {
            return []
        }
        let entries: [[String: Any]]
        if let list = raw as? [[String: Any]] {
            entries = list
        } else if let dict = raw as? [String: Any],
                  let items = dict["items"] as? [[String: Any]]
        {
            entries = items
        } else {
            return []
        }
        guard entries.count <= maximumReceiptLines else { return [] }
        return entries.compactMap(Self.parseStagingEntry)
    }

    private static func parseReceiptEvent(_ object: [String: Any]) -> AppAutoPatchLabelEvent? {
        guard let label = object["label"] as? String,
              !label.isEmpty,
              let observedAt = parseTimestamp(object["timestamp"])
        else {
            return nil
        }
        let stage: PatcherProgressStageV1
        if let rawStatus = object["status"] as? String {
            switch rawStatus.lowercased() {
            case "success", "succeeded", "attempted":
                stage = .attempted
            case "failed", "failure", "error":
                stage = .failed
            case "deferred":
                stage = .deferred
            default:
                return nil
            }
        } else if let exitCode = parseInteger(object["exitCode"]) {
            stage = exitCode == 0 ? .attempted : .failed
        } else {
            return nil
        }
        return AppAutoPatchLabelEvent(
            label: label,
            stage: stage,
            observedAt: observedAt,
            targetVersion: parseOptionalVersion(object["targetVersion"] ?? object["version"])
        )
    }

    private static func parseDeferralRecord(_ object: [String: Any]) -> [AppAutoPatchLabelEvent] {
        guard let observedAt = parseTimestamp(object["timestamp"]) else { return [] }
        if let rawStatus = (object["status"] ?? object["event"] ?? object["type"]) as? String {
            let normalized = rawStatus.lowercased()
            let acceptedStatuses: Set<String> = [
                "deferred", "deferral", "user_deferred", "focus_deferred", "metered_deferred",
            ]
            guard acceptedStatuses.contains(normalized) else { return [] }
        }
        let targetVersion = parseOptionalVersion(object["targetVersion"])
        if let label = object["label"] as? String, !label.isEmpty {
            return [AppAutoPatchLabelEvent(
                label: label,
                stage: .deferred,
                observedAt: observedAt,
                targetVersion: targetVersion
            )]
        }
        if let labels = object["labels"] as? [String] {
            return labels.compactMap { label in
                guard !label.isEmpty else { return nil }
                return AppAutoPatchLabelEvent(
                    label: label,
                    stage: .deferred,
                    observedAt: observedAt,
                    targetVersion: targetVersion
                )
            }
        }
        return []
    }

    private static func parseStagingEntry(_ object: [String: Any]) -> AppAutoPatchLabelEvent? {
        guard let label = object["label"] as? String,
              !label.isEmpty,
              let observedAt = parseTimestamp(
                  object["completedAt"] ?? object["stagedAt"] ?? object["timestamp"]
              )
        else {
            return nil
        }
        let rawStatus = (object["status"] as? String)?.lowercased()
        let completedFlag = parseBool(object["completed"])
        let stage: PatcherProgressStageV1
        if let rawStatus {
            switch rawStatus {
            case "staged", "completed":
                guard completedFlag != false else { return nil }
                stage = .staged
            case "failed", "error":
                stage = .failed
            default:
                // Downloading, partial, interrupted, or unknown statuses are never `.staged`.
                return nil
            }
        } else if completedFlag == true {
            stage = .staged
        } else {
            return nil
        }
        return AppAutoPatchLabelEvent(
            label: label,
            stage: stage,
            observedAt: observedAt,
            targetVersion: parseOptionalVersion(
                object["targetVersion"] ?? object["stagedVersion"] ?? object["version"]
            )
        )
    }

    private static func boundedRegularJSONFiles(
        inDirectory directoryPath: String,
        maximumFiles: Int
    ) -> [String] {
        guard maximumFiles > 0 else { return [] }
        let descriptor = Darwin.open(
            directoryPath,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard descriptor >= 0 else { return [] }
        var directoryStatus = stat()
        guard fstat(descriptor, &directoryStatus) == 0,
              (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
              let directoryStream = fdopendir(descriptor)
        else {
            _ = Darwin.close(descriptor)
            return []
        }
        defer { _ = closedir(directoryStream) }

        var names: [String] = []
        var scannedEntries = 0
        while let entry = readdir(directoryStream) {
            scannedEntries += 1
            guard scannedEntries <= AppAutoPatchCollectorDefaults.maximumDirectoryEntries else {
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { cString in
                    String(cString: cString)
                }
            }
            if name.hasSuffix(".json"), !name.hasPrefix(".") {
                names.append(name)
            }
        }
        let selected = names.sorted().suffix(maximumFiles)
        return selected.map { "\(directoryPath)/\($0)" }
    }

    package static func defaultHelperRunningProbe(
        runner: any AppObservationProcessRunning = DarwinAppObservationProcessRunner()
    ) -> Bool? {
        guard let result = runner.run(
            executablePath: psExecutablePath,
            arguments: DarwinPendingAppRunningStateObserver.psArguments,
            maximumBytes: DarwinPendingAppRunningStateObserver.defaultMaximumProcessOutputBytes,
            timeout: DarwinPendingAppRunningStateObserver.defaultProcessTimeout
        ),
              !result.timedOut,
              !result.truncated,
              result.exitStatus == 0,
              let output = String(data: result.stdout, encoding: .utf8)
        else {
            return nil
        }
        let targetName = AppAutoPatchCollectorDefaults.helperProcessName
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
        var incomplete = lines.isEmpty
        for line in lines {
            guard let path = runner.commandPath(from: line) else {
                incomplete = true
                continue
            }
            if path.hasSuffix("/\(targetName)") { return true }
        }
        return incomplete ? nil : false
    }

    private static func validOptionalStringArray(_ value: Any?) -> Bool {
        guard let value else { return true }
        return value is [String]
    }

    private static func parseOptionalVersion(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty, text.lowercased() != "unknown" else {
            return nil
        }
        return text
    }

    private static func parseBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else {
            return nil
        }
        return number.boolValue
    }

    private static func parseInteger(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue.rounded() == doubleValue else { return nil }
        return number.int64Value
    }

    package static func parseTimestamp(_ value: Any?) -> UInt64? {
        if let text = value as? String {
            return parseISO8601UnixSeconds(text)
        }
        if let number = value as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID()
        {
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite,
                  doubleValue >= 0,
                  doubleValue.rounded() == doubleValue
            else {
                return nil
            }
            let seconds = number.uint64Value
            guard seconds <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds) else {
                return nil
            }
            return seconds
        }
        return nil
    }

    private static func parseISO8601UnixSeconds(_ value: String) -> UInt64? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: value) ?? {
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            return plain.date(from: value)
        }()
        guard let date else { return nil }
        let seconds = date.timeIntervalSince1970
        guard seconds >= 0,
              seconds <= Double(DeviceAuthenticationV2Limits.maximumUnixSeconds)
        else {
            return nil
        }
        return UInt64(seconds.rounded(.down))
    }
}
