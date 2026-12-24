import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization

package struct AppObservationProcessResult: Equatable, Sendable {
    package let exitStatus: Int32
    package let stdout: Data
    package let truncated: Bool
    package let timedOut: Bool

    package init(
        exitStatus: Int32,
        stdout: Data,
        truncated: Bool = false,
        timedOut: Bool = false
    ) {
        self.exitStatus = exitStatus
        self.stdout = stdout
        self.truncated = truncated
        self.timedOut = timedOut
    }
}

package protocol AppObservationProcessRunning: Sendable {
    func executablePath(forPID pid: Int32) -> String?

    func run(
        executablePath: String,
        arguments: [String],
        maximumBytes: Int,
        timeout: TimeInterval
    ) -> AppObservationProcessResult?
}

extension AppObservationProcessRunning {
    func commandPath(from line: Substring) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.utf8.first == 0x2F { return trimmed }
        let fields = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard fields.count == 2, let pid = Int32(fields[0]), pid > 0 else { return nil }
        let command = fields[1].trimmingCharacters(in: .whitespaces)
        if command.utf8.first == 0x2F { return command }
        guard let path = executablePath(forPID: pid), path.utf8.first == 0x2F else { return nil }
        return path
    }
}

/// Runs one fixed read-only executable with no shell, closed arguments, no stdin,
/// and hard byte and wall-clock limits.
package struct DarwinAppObservationProcessRunner: AppObservationProcessRunning {
    private let environment: [String: String]?
    /// Whether standard error is part of the output. Otherwise it is discarded.
    private let mergesStandardError: Bool

    package init(environment: [String: String]? = nil, mergesStandardError: Bool = false) {
        self.environment = environment
        self.mergesStandardError = mergesStandardError
    }

    package func executablePath(forPID pid: Int32) -> String? {
        // XNU proc_pidinfo exempts PROC_PIDPATHINFO from the same-user check.
        // Security policy or process exit can still prevent a lookup.
        let capacity = 4 * Int(MAXPATHLEN)
        var buffer = [UInt8](repeating: 0, count: capacity)
        let length = proc_pidpath(pid, &buffer, UInt32(capacity))
        guard length > 0, length < buffer.count else { return nil }
        return String(validating: buffer.prefix(Int(length)), as: UTF8.self)
    }

    package func run(
        executablePath: String,
        arguments: [String],
        maximumBytes: Int,
        timeout: TimeInterval
    ) -> AppObservationProcessResult? {
        guard maximumBytes > 0, timeout > 0 else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = pipe
        if mergesStandardError {
            process.standardError = pipe
        } else {
            process.standardError = FileHandle.nullDevice
        }
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }

        let reader = pipe.fileHandleForReading
        let readResult = Self.readBounded(
            descriptor: reader.fileDescriptor,
            maximumBytes: maximumBytes,
            timeout: timeout
        )
        // A child whose output has ended is exiting. Let it, so that its own status is read.
        Self.stop(process, exitGrace: readResult.map { $0.timedOut || $0.truncated } == false ? 2 : 0)
        try? reader.close()
        guard let readResult else { return nil }
        return AppObservationProcessResult(
            exitStatus: process.terminationStatus,
            stdout: readResult.data,
            truncated: readResult.truncated,
            timedOut: readResult.timedOut
        )
    }

    private struct BoundedRead {
        let data: Data
        let truncated: Bool
        let timedOut: Bool
    }

    private static func readBounded(
        descriptor: Int32,
        maximumBytes: Int,
        timeout: TimeInterval
    ) -> BoundedRead? {
        let deadline = Date().addingTimeInterval(timeout)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var timedOut = false
        while data.count <= maximumBytes {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                timedOut = true
                break
            }
            var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let waitMilliseconds = Int32(min(remaining * 1000 + 1, 1000))
            let ready = poll(&pending, 1, waitMilliseconds)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            let remainingCapacity = (maximumBytes + 1) - data.count
            let count = Darwin.read(descriptor, &buffer, min(buffer.count, remainingCapacity))
            if count > 0 {
                data.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno != EINTR && errno != EAGAIN {
                return nil
            }
        }
        let truncated = data.count > maximumBytes
        let boundedData = truncated ? Data(data.prefix(maximumBytes)) : data
        return BoundedRead(data: boundedData, truncated: truncated, timedOut: timedOut)
    }

    private static func stop(_ process: Process, exitGrace: TimeInterval) {
        var graced = 0.0
        while process.isRunning, graced < exitGrace {
            Thread.sleep(forTimeInterval: 0.02)
            graced += 0.02
        }
        if process.isRunning { process.terminate() }
        var waited = 0.0
        while process.isRunning, waited < 2 {
            Thread.sleep(forTimeInterval: 0.02)
            waited += 0.02
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
}

package enum BoundedFileReadResult: Equatable, Sendable {
    case file(data: Data, modifiedAt: UInt64)
    case missing
    case unreadable
}

package enum BoundedRegularFileReader {
    /// Bounds reads and refuses a symlink at the leaf. Fixed-path callers can
    /// also refuse links in parent components, hard links at the leaf and a file
    /// that another user owns.
    package static func read(
        atPath path: String,
        maximumBytes: Int,
        requireConfinedPath: Bool = false,
        requiredOwner: uid_t? = nil
    ) -> BoundedFileReadResult {
        guard maximumBytes > 0, !path.isEmpty else { return .unreadable }
        let noFollow = requireConfinedPath ? O_NOFOLLOW_ANY : O_NOFOLLOW
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | noFollow)
        guard descriptor >= 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .unreadable
        }
        defer { _ = Darwin.close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              (!requireConfinedPath || metadata.st_nlink == 1),
              requiredOwner == nil || metadata.st_uid == requiredOwner,
              metadata.st_size >= 0,
              metadata.st_size <= off_t(maximumBytes)
        else {
            return .unreadable
        }

        var data = Data()
        data.reserveCapacity(Int(metadata.st_size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                guard data.count <= maximumBytes - count else { return .unreadable }
                data.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno != EINTR {
                return .unreadable
            }
        }
        let modifiedSeconds = metadata.st_mtimespec.tv_sec
        let modifiedAt = modifiedSeconds >= 0 ? UInt64(modifiedSeconds) : 0
        return .file(data: data, modifiedAt: modifiedAt)
    }
}

/// Read-only observer for one scoped pending native catalogue app's running state.
/// Implementations never return process lists, PIDs, paths, or user identities.
public protocol PendingAppRunningStateObserving: Sendable {
    func observeRunningState(
        bundleIdentifier: String,
        sampledAt: UInt64
    ) -> PendingAppEvidenceV1

    /// An observer for one reporting pass, which may reuse the host reads it
    /// has already made. Discard it when the pass ends.
    func observationPass() -> any PendingAppRunningStateObserving
}

extension PendingAppRunningStateObserving {
    public func observationPass() -> any PendingAppRunningStateObserving { self }
}

package enum AppBundleIdentifierLookup: Equatable, Sendable {
    case identifier(String)
    case missing
    case unreadable
}

/// Samples whether one scoped bundle identifier is currently running across user
/// sessions by reading bounded `/bin/ps` executable paths and matching enclosing
/// `.app/Contents/Info.plist` bundle identifiers without executing or signalling
/// anything. Any probe error, truncation, timeout, or indeterminate bundle fails
/// closed to `.unknown`, never `.notRunning`.
public struct DarwinPendingAppRunningStateObserver: PendingAppRunningStateObserving {
    private static let psExecutablePath = "/bin/ps"
    package static let psArguments = ["-axo", "pid=,comm="]
    package static let defaultMaximumProcessOutputBytes = 2 * 1024 * 1024
    package static let defaultProcessTimeout: TimeInterval = 5
    package static let defaultMaximumInfoPlistBytes = 1024 * 1024
    package static let defaultMaximumCandidateBundles = 512

    private let processRunner: any AppObservationProcessRunning
    private let bundleIdentifierReader: @Sendable (String, Int) -> AppBundleIdentifierLookup
    private let maximumProcessOutputBytes: Int
    private let processTimeout: TimeInterval
    private let maximumInfoPlistBytes: Int
    private let maximumCandidateBundles: Int

    public init() {
        self.init(
            processRunner: DarwinAppObservationProcessRunner(),
            bundleIdentifierReader: { path, limit in
                Self.readBundleIdentifier(atBundlePath: path, maximumBytes: limit)
            }
        )
    }

    package init(
        processRunner: any AppObservationProcessRunning,
        bundleIdentifierReader: @escaping @Sendable (String, Int) -> AppBundleIdentifierLookup = { path, limit in
            DarwinPendingAppRunningStateObserver.readBundleIdentifier(
                atBundlePath: path,
                maximumBytes: limit
            )
        },
        maximumProcessOutputBytes: Int = DarwinPendingAppRunningStateObserver.defaultMaximumProcessOutputBytes,
        processTimeout: TimeInterval = DarwinPendingAppRunningStateObserver.defaultProcessTimeout,
        maximumInfoPlistBytes: Int = DarwinPendingAppRunningStateObserver.defaultMaximumInfoPlistBytes,
        maximumCandidateBundles: Int = DarwinPendingAppRunningStateObserver.defaultMaximumCandidateBundles
    ) {
        self.processRunner = processRunner
        self.bundleIdentifierReader = bundleIdentifierReader
        self.maximumProcessOutputBytes = maximumProcessOutputBytes
        self.processTimeout = processTimeout
        self.maximumInfoPlistBytes = maximumInfoPlistBytes
        self.maximumCandidateBundles = maximumCandidateBundles
    }

    public func observationPass() -> any PendingAppRunningStateObserving {
        passScoped()
    }

    /// Takes the process sample at most once and reads each bundle's identifier
    /// at most once, failures included, so a pass keeps failing closed.
    package func passScoped() -> Self {
        let reads = PendingAppPassReads(source: processRunner, reader: bundleIdentifierReader)
        return Self(
            processRunner: reads,
            bundleIdentifierReader: { path, limit in reads.bundleIdentifier(atPath: path, maximumBytes: limit) },
            maximumProcessOutputBytes: maximumProcessOutputBytes,
            processTimeout: processTimeout,
            maximumInfoPlistBytes: maximumInfoPlistBytes,
            maximumCandidateBundles: maximumCandidateBundles
        )
    }

    package func bundleIdentifier(atBundlePath path: String) -> AppBundleIdentifierLookup {
        bundleIdentifierReader(path, maximumInfoPlistBytes)
    }

    public func observeRunningState(
        bundleIdentifier: String,
        sampledAt: UInt64
    ) -> PendingAppEvidenceV1 {
        guard Self.accepts(bundleIdentifier: bundleIdentifier, sampledAt: sampledAt),
              let candidateBundles = self.candidateBundles()
        else {
            return PendingAppEvidenceV1(result: .unknown)
        }

        var incomplete = candidateBundles.incomplete
        for bundlePath in candidateBundles.paths {
            switch bundleIdentifierReader(bundlePath, maximumInfoPlistBytes) {
            case .identifier(let found):
                if found.utf8.elementsEqual(bundleIdentifier.utf8) {
                    return PendingAppEvidenceV1(
                        result: .observed,
                        observedAt: sampledAt,
                        runningState: .running
                    )
                }
            case .missing, .unreadable:
                // A sampled executable can outlive its on-disk bundle metadata.
                incomplete = true
            }
        }

        guard !incomplete else {
            return PendingAppEvidenceV1(result: .unknown)
        }
        return PendingAppEvidenceV1(
            result: .observed,
            observedAt: sampledAt,
            runningState: .notRunning
        )
    }

    package static func accepts(bundleIdentifier: String, sampledAt: UInt64) -> Bool {
        !bundleIdentifier.isEmpty
            && UInt64(bundleIdentifier.utf8.count) <= AppObservationReceiptsLimitsV1.bundleIdentifierUtf8Bytes
            && sampledAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds)
    }

    /// Retains reporting's bounded process source and candidate rules. Missing
    /// paths cannot prove absence, and an unusable sample supplies no candidates.
    package func candidateBundles() -> (paths: [String], incomplete: Bool)? {
        guard let result = processRunner.run(
            executablePath: Self.psExecutablePath,
            arguments: Self.psArguments,
            maximumBytes: maximumProcessOutputBytes,
            timeout: processTimeout
        ), !result.timedOut, !result.truncated, result.exitStatus == 0,
            let output = String(data: result.stdout, encoding: .utf8)
        else { return nil }
        return uniqueCandidateBundles(fromProcessOutput: output, limit: maximumCandidateBundles)
    }

    private static func enclosingAppBundlePaths(forCommandPath path: String) -> [String] {
        let components = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard components.count >= 2 else { return [] }
        var paths: [String] = []
        for index in 0 ..< (components.count - 1)
            where components[index].lowercased().hasSuffix(".app") && components[index + 1].lowercased() == "contents"
        {
            paths.append("/" + components[0 ... index].joined(separator: "/"))
        }
        return paths
    }

    private func uniqueCandidateBundles(
        fromProcessOutput output: String,
        limit: Int
    ) -> (paths: [String], incomplete: Bool)? {
        // A volume can distinguish spellings that Swift strings compare equal.
        var seen: Set<Data> = []
        var bundles: [String] = []
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
        var incomplete = lines.isEmpty
        for line in lines {
            // For another user's process, ps can show only "(name)". A visible
            // match still proves running, but this sample cannot prove absence.
            guard let path = processRunner.commandPath(from: line) else {
                incomplete = true
                continue
            }
            for bundlePath in Self.enclosingAppBundlePaths(forCommandPath: path) {
                guard seen.insert(Data(bundlePath.utf8)).inserted else { continue }
                guard bundles.count < limit else { return nil }
                bundles.append(bundlePath)
            }
        }
        return (bundles, incomplete)
    }

    package static func readBundleIdentifier(
        atBundlePath bundlePath: String,
        maximumBytes: Int
    ) -> AppBundleIdentifierLookup {
        let plistPath = "\(bundlePath)/Contents/Info.plist"
        switch BoundedRegularFileReader.read(atPath: plistPath, maximumBytes: maximumBytes) {
        case .missing:
            return .missing
        case .unreadable:
            return .unreadable
        case .file(let data, _):
            guard let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any],
                  let identifier = plist["CFBundleIdentifier"] as? String,
                  !identifier.isEmpty
            else {
                return .unreadable
            }
            return .identifier(identifier)
        }
    }
}

/// The host reads of one pending-app pass. The observer calls `run` with the
/// same fixed `ps` command every time, so one result serves the whole pass.
private final class PendingAppPassReads: AppObservationProcessRunning {
    private struct Reads {
        var sample: AppObservationProcessResult??
        var executablePaths: [Int32: String?] = [:]
        var identifiers: [Data: AppBundleIdentifierLookup] = [:]
    }

    private let source: any AppObservationProcessRunning
    private let reader: @Sendable (String, Int) -> AppBundleIdentifierLookup
    private let reads = Mutex(Reads())

    init(
        source: any AppObservationProcessRunning,
        reader: @escaping @Sendable (String, Int) -> AppBundleIdentifierLookup
    ) {
        self.source = source
        self.reader = reader
    }

    func executablePath(forPID pid: Int32) -> String? {
        reads.withLock { reads in
            if let known = reads.executablePaths[pid] { return known }
            let path = source.executablePath(forPID: pid)
            reads.executablePaths.updateValue(path, forKey: pid)
            return path
        }
    }

    func run(
        executablePath: String,
        arguments: [String],
        maximumBytes: Int,
        timeout: TimeInterval
    ) -> AppObservationProcessResult? {
        reads.withLock { reads in
            if let sample = reads.sample { return sample }
            let sample = source.run(
                executablePath: executablePath,
                arguments: arguments,
                maximumBytes: maximumBytes,
                timeout: timeout
            )
            reads.sample = .some(sample)
            return sample
        }
    }

    func bundleIdentifier(atPath path: String, maximumBytes: Int) -> AppBundleIdentifierLookup {
        let key = Data(path.utf8)
        return reads.withLock { reads in
            if let known = reads.identifiers[key] { return known }
            let lookup = reader(path, maximumBytes)
            reads.identifiers[key] = lookup
            return lookup
        }
    }
}
