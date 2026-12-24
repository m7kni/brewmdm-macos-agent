import BrewMDMProtocol
import CoreFoundation
import Darwin
import Foundation
import Synchronization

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

    /// An observer for one reporting pass, which may reuse the host reads it
    /// has already made. Discard it when the pass ends.
    func observationPass() -> any AppAutoPatchProgressObserving
}

extension AppAutoPatchProgressObserving {
    public func observationPass() -> any AppAutoPatchProgressObserving { self }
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
    func read(expectedRelease: String) -> AppAutoPatchLocalState
    /// The newest 4.1.0 install receipt of one label at one version, or nil without one.
    func latestInstall(label: String, targetVersion: String) -> AppAutoPatchInstallRecord?
    /// When the label's update was deferred, if the newest 4.1.0 history entry
    /// up to the time given says that it was.
    func latestDeferral(label: String, notAfter: UInt64) -> UInt64?
}

extension AppAutoPatchStateReading {
    package func latestInstall(label _: String, targetVersion _: String) -> AppAutoPatchInstallRecord? { nil }
    package func latestDeferral(label _: String, notAfter _: UInt64) -> UInt64? { nil }
}

package enum AppAutoPatchReleaseMatcher {
    /// Checks the installed bundle against the exact release and checks that
    /// the compliance file reports a version consistent with it.
    package static func matches(
        expectedRelease: String,
        installedApp: AppAutoPatchInstalledAppInfo?,
        complianceVersion: String?
    ) -> Bool {
        guard let installedApp,
              matchesInstalled(expectedRelease: expectedRelease, installedApp: installedApp),
              let complianceVersion
        else {
            return false
        }
        if installedApp.usesShortComplianceVersion {
            return complianceVersion == installedApp.shortVersion
        }
        return matchesComplianceVersion(expectedRelease: expectedRelease, raw: complianceVersion)
    }

    fileprivate static func matchesInstalled(
        expectedRelease: String,
        installedApp: AppAutoPatchInstalledAppInfo
    ) -> Bool {
        guard installedApp.bundleIdentifier == AppAutoPatchCollectorDefaults.bundleIdentifier,
              !installedApp.shortVersion.isEmpty
        else { return false }
        return matchesInstalled(
            expectedRelease: expectedRelease,
            shortVersion: installedApp.shortVersion,
            buildVersion: installedApp.buildVersion
        )
    }

    private static func matchesInstalled(
        expectedRelease: String,
        shortVersion: String,
        buildVersion: String?
    ) -> Bool {
        guard let buildVersion, !buildVersion.isEmpty else { return false }
        return ["\(shortVersion).\(buildVersion)", "\(shortVersion)-\(buildVersion)", "\(shortVersion)+\(buildVersion)"].contains(expectedRelease)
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

    public func observationPass() -> any AppAutoPatchProgressObserving {
        AppAutoPatchProgressCollector(
            stateReader: AppAutoPatchPassStateReader(source: stateReader),
            complianceFreshnessSeconds: complianceFreshnessSeconds,
            maxEvidenceAgeSeconds: maxEvidenceAgeSeconds
        )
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

        let state = stateReader.read(expectedRelease: target.expectedPatcherRelease)
        guard let installedApp = state.installedApp,
              let compliance = state.compliance,
              AppAutoPatchReleaseMatcher.matches(
                  expectedRelease: target.expectedPatcherRelease,
                  installedApp: installedApp,
                  complianceVersion: compliance.appVersion
              ),
              compliance.modifiedAt <= sampledAt
        else {
            return PatcherProgressEvidenceV1(result: .unknown)
        }

        if installedApp.usesShortComplianceVersion {
            return observeStable(
                compliance,
                lastInstall: stateReader.latestInstall(label: target.patcherLabel, targetVersion: target.targetVersion),
                target: target,
                sampledAt: sampledAt
            )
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

    /// Combines the last check, from the documented snapshot, with the newest
    /// install receipt of the label at the scoped version. The newer one says
    /// where the title stands.
    private func observeStable(
        _ compliance: AppAutoPatchComplianceSnapshot,
        lastInstall: AppAutoPatchInstallRecord?,
        target: PatcherProgressScopeTarget,
        sampledAt: UInt64
    ) -> PatcherProgressEvidenceV1 {
        func names(_ labels: [String]) -> Bool {
            labels.contains { $0.utf8.elementsEqual(target.patcherLabel.utf8) }
        }
        // The snapshot dates the check, not the last failure of a broken label.
        // An omitted pending label or a fleet-wide success time is not title evidence.
        let broken = names(compliance.brokenLabels)
        var detectedAt: UInt64?
        if !broken, names(compliance.pendingLabels),
           let status = compliance.status, ["Pending", "Deadline approaching", "Overdue"].contains(status),
           let discovered = compliance.lastDiscoveryAt,
           discovered >= target.issuedAt, discovered <= compliance.modifiedAt
        {
            detectedAt = discovered
        }

        var newestAt = detectedAt
        var newestStage: PatcherProgressStageV1? = .detected
        // A skipped install changed nothing, so the update still waits.
        if let install = lastInstall, install.outcome != .skipped, install.observedAt >= target.issuedAt {
            guard install.observedAt <= sampledAt else { return PatcherProgressEvidenceV1(result: .unknown) }
            // A check that failed after the install leaves nothing known.
            let overtaken = broken && install.observedAt <= (compliance.lastDiscoveryAt ?? .max)
            if !overtaken, install.observedAt >= (detectedAt ?? 0) {
                newestAt = install.observedAt
                newestStage = install.observedAt == detectedAt ? nil : Self.stage(install.outcome)
            }
        }
        // People at the Mac can write to the history folder, so it can only turn
        // a pending update into a deferred one.
        if newestStage == .detected, let detectedAt,
           let deferredAt = stateReader.latestDeferral(label: target.patcherLabel, notAfter: sampledAt),
           deferredAt >= detectedAt
        {
            newestAt = deferredAt
            newestStage = .deferred
        }
        guard let observedAt = newestAt, let stage = newestStage else { return PatcherProgressEvidenceV1(result: .unknown) }
        if sampledAt - compliance.modifiedAt >= complianceFreshnessSeconds || sampledAt - observedAt > maxEvidenceAgeSeconds {
            return PatcherProgressEvidenceV1(result: .stale, observedAt: observedAt)
        }
        return PatcherProgressEvidenceV1(result: .observed, observedAt: observedAt, stage: stage)
    }

    /// An install that ran to its end is an attempt: only inventory shows a version.
    private static func stage(_ outcome: AppAutoPatchInstallRecord.Outcome) -> PatcherProgressStageV1? {
        switch outcome {
        case .success: .attempted
        case .failure: .failed
        case .skipped, .unreadable: nil
        }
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

/// Reads local state once for each expected release, and for each label and version, in one pass.
private final class AppAutoPatchPassStateReader: AppAutoPatchStateReading {
    private let source: any AppAutoPatchStateReading
    private let states = Mutex<[String: AppAutoPatchLocalState]>([:])
    private let installs = Mutex<[[String]: AppAutoPatchInstallRecord?]>([:])

    init(source: any AppAutoPatchStateReading) {
        self.source = source
    }

    func read(expectedRelease: String) -> AppAutoPatchLocalState {
        states.withLock { states in
            if let known = states[expectedRelease] { return known }
            let state = source.read(expectedRelease: expectedRelease)
            states[expectedRelease] = state
            return state
        }
    }

    func latestDeferral(label: String, notAfter: UInt64) -> UInt64? {
        source.latestDeferral(label: label, notAfter: notAfter)
    }

    func latestInstall(label: String, targetVersion: String) -> AppAutoPatchInstallRecord? {
        let key = [label, targetVersion]
        return installs.withLock { installs in
            if let known = installs[key] { return known }
            let install = source.latestInstall(label: label, targetVersion: targetVersion)
            installs.updateValue(install, forKey: key)
            return install
        }
    }
}

/// Strictly read-only, bounded macOS filesystem reader for App Auto-Patch 4
/// (`/Applications/App Auto-Patch.app` and `/Library/Application Support/AppAutoPatch`).
/// Never follows symlinks, modifies files or executes commands.
package struct DarwinAppAutoPatchStateReader: AppAutoPatchStateReading {
    private let applicationBundlePath: String
    private let supportDirectoryPath: String
    private let helperRunningProbe: @Sendable () -> Bool?
    private let maximumFileBytes: Int
    private let maximumDeferralFiles: Int
    private let maximumReceiptLines: Int
    /// Only App Auto-Patch's root helper writes install receipts.
    private let receiptOwner: uid_t

    package init(
        applicationBundlePath: String = AppAutoPatchCollectorDefaults.applicationBundlePath,
        supportDirectoryPath: String = AppAutoPatchCollectorDefaults.supportDirectoryPath,
        helperRunningProbe: (@Sendable () -> Bool?)? = nil,
        maximumFileBytes: Int = AppAutoPatchCollectorDefaults.maximumStateFileBytes,
        maximumDeferralFiles: Int = AppAutoPatchCollectorDefaults.maximumDeferralFiles,
        maximumReceiptLines: Int = AppAutoPatchCollectorDefaults.maximumReceiptLines,
        receiptOwner: uid_t = 0
    ) {
        self.applicationBundlePath = applicationBundlePath
        self.supportDirectoryPath = supportDirectoryPath
        self.helperRunningProbe = helperRunningProbe ?? Self.defaultHelperRunningProbe
        self.maximumFileBytes = maximumFileBytes
        self.maximumDeferralFiles = maximumDeferralFiles
        self.maximumReceiptLines = maximumReceiptLines
        self.receiptOwner = receiptOwner
    }

    package func read(expectedRelease: String) -> AppAutoPatchLocalState {
        guard let installedApp = readInstalledApp(),
              AppAutoPatchReleaseMatcher.matchesInstalled(expectedRelease: expectedRelease, installedApp: installedApp)
        else { return AppAutoPatchLocalState(installedApp: nil, compliance: nil, events: []) }

        // Stable 4.1.0 only has documented compliance fields, install receipts
        // (latestInstall) and the deferral history (latestDeferral). Do not
        // read the other files or query the process table for this release.
        if installedApp.usesShortComplianceVersion {
            let compliance = hasInstalledExecutable() ? readCompliance(documentedStableFormat: true) : nil
            return AppAutoPatchLocalState(installedApp: installedApp, compliance: compliance, events: [])
        }
        let compliance = readCompliance(documentedStableFormat: false)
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

    package func latestInstall(label: String, targetVersion: String) -> AppAutoPatchInstallRecord? {
        AppAutoPatchInstallReceipts(
            directoryPath: "\(supportDirectoryPath)/receipts", maximumFileBytes: maximumFileBytes, owner: receiptOwner
        ).latest(label: label, targetVersion: targetVersion)
    }

    /// One file for each entry, `<label>_<Unix time>.json`, in a folder only
    /// root can create: https://appautopatch.app/operations/files-and-folders/
    /// The app writes them as the person at the Mac, so a file's owner is not
    /// checked. `eventType` is a member of `DeferralEventRecord` in the 4.1.0
    /// (160) package.
    package func latestDeferral(label: String, notAfter: UInt64) -> UInt64? {
        let directoryPath = "\(supportDirectoryPath)/deferral-events"
        guard !label.isEmpty,
              let listing = Self.jsonFileNames(inDirectory: directoryPath),
              listing.owner == receiptOwner, listing.complete
        else { return nil }
        let entries = listing.names.compactMap { name in
            AppAutoPatchInstallReceipts.recordTime(name, label: label).map { (time: $0, name: name) }
        }
        guard let newest = entries.filter({ $0.time.seconds <= notAfter }).max(by: { $0.time < $1.time }),
              case .file(let data, _) = readStateFile("\(directoryPath)/\(newest.name)"),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Self.hasUniqueTopLevelMembers(data, count: object.count),
              let eventType = object["eventType"] as? String,
              ["userDeferred", "focusSuppressed"].contains(eventType)
        else { return nil }
        return newest.time.seconds
    }

    private func hasInstalledExecutable() -> Bool {
        let executablePath = "\(applicationBundlePath)/Contents/MacOS/App Auto-Patch"
        let descriptor = Darwin.open(executablePath, O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { return false }
        defer { _ = Darwin.close(descriptor) }
        var metadata = stat()
        return fstat(descriptor, &metadata) == 0 && (metadata.st_mode & S_IFMT) == S_IFREG
            && metadata.st_nlink == 1 && metadata.st_size > 0
            && (metadata.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) != 0
    }

    private func readStateFile(_ path: String) -> BoundedFileReadResult {
        BoundedRegularFileReader.read(atPath: path, maximumBytes: maximumFileBytes, requireConfinedPath: true)
    }

    private func readInstalledApp() -> AppAutoPatchInstalledAppInfo? {
        let plistPath = "\(applicationBundlePath)/Contents/Info.plist"
        guard case .file(let data, _) = readStateFile(plistPath),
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

    private func readCompliance(documentedStableFormat: Bool) -> AppAutoPatchComplianceSnapshot? {
        let compliancePath = "\(supportDirectoryPath)/compliance.json"
        guard case .file(let data, let modifiedAt) = readStateFile(compliancePath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !documentedStableFormat || Self.hasUniqueTopLevelMembers(data, count: object.count),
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
            helperRunning: documentedStableFormat ? nil : helperRunningProbe(),
            appVersion: object["appVersion"] as? String,
            status: object["status"] as? String,
            pendingLabels: pendingLabels,
            brokenLabels: brokenLabels,
            lastDiscoveryAt: lastDiscoveryAt
        )
    }

    static func hasUniqueTopLevelMembers(_ bytes: Data, count: Int) -> Bool {
        // Foundation validates structure and decodes names but collapses duplicate
        // keys. Count members of the parsed UTF-8 object before trusting its fields.
        guard String(data: bytes, encoding: .utf8) != nil else { return false }
        var depth = 0
        var members = 0
        var inString = false
        var escaped = false
        for byte in bytes {
            guard byte != 0 else { return false }
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x7B, 0x5B: depth += 1
            case 0x7D, 0x5D: depth -= 1
            case 0x3A where depth == 1: members += 1
            default: break
            }
        }
        return members == count
    }

    private func readReceipts() -> [AppAutoPatchLabelEvent] {
        let receiptsPath = "\(supportDirectoryPath)/receipts.jsonl"
        guard case .file(let data, _) = readStateFile(receiptsPath),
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
            guard case .file(let data, _) = readStateFile(filePath),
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
        guard case .file(let data, _) = readStateFile(stagingPath),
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
        guard maximumFiles > 0, let listing = jsonFileNames(inDirectory: directoryPath) else { return [] }
        return listing.names.sorted().suffix(maximumFiles).map { "\(directoryPath)/\($0)" }
    }

    struct DirectoryListing {
        let names: [String]
        let complete: Bool
        let owner: uid_t
    }

    /// The visible JSON file names in a directory reached without a link, or nil
    /// when it cannot be read. The listing stops at a fixed number of entries.
    static func jsonFileNames(inDirectory directoryPath: String) -> DirectoryListing? {
        let descriptor = Darwin.open(
            directoryPath,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else { return nil }
        var directoryStatus = stat()
        guard fstat(descriptor, &directoryStatus) == 0,
              (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
              let directoryStream = fdopendir(descriptor)
        else {
            _ = Darwin.close(descriptor)
            return nil
        }
        defer { _ = closedir(directoryStream) }

        var names: [String] = []
        var scannedEntries = 0
        while let entry = readdir(directoryStream) {
            scannedEntries += 1
            guard scannedEntries <= AppAutoPatchCollectorDefaults.maximumDirectoryEntries else {
                return DirectoryListing(names: names, complete: false, owner: directoryStatus.st_uid)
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
        return DirectoryListing(names: names, complete: true, owner: directoryStatus.st_uid)
    }

    private static func defaultHelperRunningProbe() -> Bool? {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0, capacity <= 16_384 else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride)))
        guard count > 0, count < capacity, pids.prefix(count).contains(getpid()) else { return nil }
        return helperRunning(pids.prefix(count).lazy.filter { $0 > 0 }.map {
            DarwinAppObservationProcessRunner().executablePath(forPID: $0)
        })
    }

    package static func helperRunning(_ executablePaths: some Sequence<String?>) -> Bool? {
        let helperName = AppAutoPatchCollectorDefaults.helperProcessName
        let bundledHelper = "\(AppAutoPatchCollectorDefaults.applicationBundlePath)/Contents/MacOS/\(helperName)"
        let privilegedHelper = "/Library/PrivilegedHelperTools/\(helperName)"
        var sawPath = false
        var incomplete = false
        for path in executablePaths {
            guard let path, path.utf8.first == 0x2F else {
                incomplete = true
                continue
            }
            if path == bundledHelper || path == privilegedHelper { return true }
            sawPath = true
        }
        return sawPath && !incomplete ? false : nil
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
