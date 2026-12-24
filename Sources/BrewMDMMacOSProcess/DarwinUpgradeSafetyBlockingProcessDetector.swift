import BrewMDMInventoryCollector
import BrewMDMProtocol
import Darwin
import Foundation

/// Reads apps in all user sessions from Darwin's process table, not the daemon's
/// Launch Services session. PIDs and paths stay local to the probe. It cannot
/// start or signal a process, nor request privileges.
package struct DarwinUpgradeSafetyBlockingProcessDetector:
    UpgradeSafetyBlockingProcessDetecting
{
    private let executablePaths: @Sendable () -> [String]?

    package init() {
        self.init(executablePaths: DarwinUpgradeSafetyProcessSnapshot.executablePaths)
    }

    package init(executablePaths: @escaping @Sendable () -> [String]?) {
        self.executablePaths = executablePaths
    }

    package func runningBundleIdentifiers(
        _ identifiers: [String]
    ) throws -> [String] {
        guard Set(identifiers).count == identifiers.count else {
            throw UpgradeSafetyDeferralError.invalidPolicy
        }
        guard !identifiers.isEmpty else { return [] }
        guard let paths = executablePaths(), !paths.isEmpty else {
            throw UpgradeSafetyDeferralError.detectionUnavailable
        }
        var running: Set<String> = []
        for bundle in try Self.bundlePaths(in: paths) {
            if let match = try Self.matchingIdentifier(at: bundle, among: identifiers) {
                running.insert(match)
            }
        }
        return running.sorted()
    }

    static func bundlePaths(in paths: [String]) throws -> [String] {
        var bundles: Set<Data> = []
        var candidates: [String] = []
        for path in paths {
            let components = path.unicodeScalars.split(separator: "/").map(String.init)
            guard path.utf8.first == 0x2F, !components.isEmpty else {
                throw UpgradeSafetyDeferralError.detectionUnavailable
            }
            for index in components.indices.dropLast() where components[index].lowercased().hasSuffix(".app") {
                let bundle = "/" + components[...index].joined(separator: "/")
                guard bundles.insert(Data(bundle.utf8)).inserted else { continue }
                guard bundles.count <= DarwinPendingAppRunningStateObserver.defaultMaximumCandidateBundles else {
                    throw UpgradeSafetyDeferralError.detectionUnavailable
                }
                candidates.append(bundle)
            }
        }
        return candidates
    }

    /// Matches bundles as the detector does without replacing the reporting probe
    /// or applying upgrade deferral's requirement for a wholly readable sample.
    package static func pendingAppObserver(
        processRunner: any AppObservationProcessRunning = DarwinAppObservationProcessRunner()
    ) -> some PendingAppRunningStateObserving {
        PendingAppObserver(source: DarwinPendingAppRunningStateObserver(processRunner: processRunner))
    }

    private static func matchingIdentifier(at bundle: String, among identifiers: [String]) throws -> String? {
        guard case .identifier(let observed) = DarwinPendingAppRunningStateObserver.readBundleIdentifier(
            atBundlePath: bundle,
            maximumBytes: DarwinPendingAppRunningStateObserver.defaultMaximumInfoPlistBytes
        ) else { throw UpgradeSafetyDeferralError.detectionUnavailable }
        return identifiers.first { $0.utf8.elementsEqual(observed.utf8) }
    }

    private struct PendingAppObserver: PendingAppRunningStateObserving {
        let source: DarwinPendingAppRunningStateObserver

        func observationPass() -> any PendingAppRunningStateObserving {
            PendingAppObserver(source: source.passScoped())
        }

        func observeRunningState(bundleIdentifier: String, sampledAt: UInt64) -> PendingAppEvidenceV1 {
            let unknown = PendingAppEvidenceV1(result: .unknown)
            guard DarwinPendingAppRunningStateObserver.accepts(bundleIdentifier: bundleIdentifier, sampledAt: sampledAt),
                  let sample = source.candidateBundles()
            else { return unknown }

            var incomplete = sample.incomplete
            for bundle in sample.paths {
                guard case .identifier(let found) = source.bundleIdentifier(atBundlePath: bundle) else {
                    incomplete = true
                    continue
                }
                if found.utf8.elementsEqual(bundleIdentifier.utf8) {
                    return PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
                }
            }
            guard !incomplete else { return unknown }
            return PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .notRunning)
        }
    }
}

private enum DarwinUpgradeSafetyProcessSnapshot {
    private static let maximumProcessCount = 16_384

    static func executablePaths() -> [String]? {
        // proc_listallpids is system-wide. Refuse a full buffer: it may have omitted processes.
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0, capacity <= maximumProcessCount else { return nil }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride)))
        guard count > 0, count < capacity, pids.prefix(count).contains(getpid()) else { return nil }

        var paths: [String] = []
        let pathCapacity = 4 * Int(MAXPATHLEN)
        var bytes = [UInt8](repeating: 0, count: pathCapacity)
        for pid in pids.prefix(count) where pid != 0 {
            // XNU exempts PROC_PIDPATHINFO from the same-user check. Do not use ps names or
            // argv as fallbacks: neither proves the executing bundle's identity.
            let length = Int(proc_pidpath(pid, &bytes, UInt32(pathCapacity)))
            if length == 0, errno == ESRCH, absentOrSystemProcess(pid) { continue }
            guard length > 0, length < bytes.count,
                  let path = String(validating: bytes.prefix(length), as: UTF8.self)
            else { return nil }
            paths.append(path)
        }
        return paths
    }

    private static func absentOrSystemProcess(_ pid: pid_t) -> Bool {
        // ESRCH from proc_pidpath can also mean a live process without a text vnode. Check
        // explicitly before treating it as an exit. Permission and other failures stay unknown.
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size)
        if read == 0 { return errno == ESRCH }
        return read == size && (info.pbsi_flags & UInt32(PROC_FLAG_SYSTEM)) != 0
    }
}
