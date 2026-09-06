import BrewMDMProtocol
import Darwin
import Foundation

package struct DaemonPrivacyGrantsPayload: Codable, Equatable, Sendable {
    package let fullDiskAccess: PrivacyGrantStateV1
    package let appManagement: PrivacyGrantStateV1
}

package enum DaemonPrivacyGrantProbe {
    package static let fullDiskAccessProtectedPath = "/Library/Application Support/com.apple.TCC/TCC.db"

    package static func fullDiskAccess(read: () throws -> Void) -> PrivacyGrantStateV1 {
        do {
            try read()
            return .granted
        } catch {
            return .undetermined
        }
    }

    package static func liveFullDiskAccess() -> PrivacyGrantStateV1 {
        fullDiskAccess {
            let descriptor = open(fullDiskAccessProtectedPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard descriptor >= 0 else { throw ConfigurationProfilesSnapshotError.unavailable }
            defer { _ = close(descriptor) }
            var byte: UInt8 = 0
            guard Darwin.read(descriptor, &byte, 1) == 1 else {
                throw ConfigurationProfilesSnapshotError.unavailable
            }
        }
    }
}

package struct ConfigurationProfilesSnapshotRecord: Codable, Equatable, Sendable {
    package let identifier: String
    package let uuid: String
    package let displayName: String?
    package let organization: String?
    package let installedAt: String?
    package let scope: ConfigurationProfileScopeV1
}

public final class ConfigurationProfilesSnapshot: @unchecked Sendable {
    private static let parentDirectory = "/Library/Application Support/BrewMDM"
    private static let snapshotName = "configuration-profiles.v1.json"
    private static let temporaryPrefix = ".configuration-profiles.v1."
    private static let maximumRawOutputBytes = 8 * 1024 * 1024
    private static let maximumSnapshotAge: TimeInterval = 15 * 60
    private static let commandDeadline: TimeInterval = 15
    private static let terminationGrace: TimeInterval = 1

    private let parentDirectory: String
    private let expectedOwnerID: uid_t
    private let expectedParentGroupID: gid_t
    private let expectedGroupID: gid_t
    private let now: @Sendable () -> Date
    private let commandRunner: @Sendable () throws -> Data

    public init() {
        parentDirectory = Self.parentDirectory
        expectedOwnerID = 0
        expectedParentGroupID = 0
        expectedGroupID = Self.serviceAccountGroupID()
        now = Date.init
        commandRunner = Self.runProfilesCommand
    }

    package init(
        parentDirectory: String,
        expectedOwnerID: uid_t,
        expectedParentGroupID: gid_t,
        expectedGroupID: gid_t,
        now: @escaping @Sendable () -> Date,
        commandRunner: @escaping @Sendable () throws -> Data
    ) {
        self.parentDirectory = parentDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedParentGroupID = expectedParentGroupID
        self.expectedGroupID = expectedGroupID
        self.now = now
        self.commandRunner = commandRunner
    }

    public func refresh() throws {
        guard geteuid() == 0 else { throw ConfigurationProfilesSnapshotError.unavailable }
        let profiles = try Self.decodeNativeOutput(try commandRunner())
        let envelope = ConfigurationProfilesSnapshotEnvelope(
            collectedAt: timestamp(now()),
            profiles: profiles
        )
        let bytes = try JSONEncoder().encode(envelope)
        guard bytes.count <= Int(DeviceFactsLimitsV1.outerIngressBytes),
              Self.valid(envelope)
        else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        try writeAtomically(bytes)
    }

    package func readFresh() throws -> [ConfigurationProfilesSnapshotRecord]? {
        let parentDescriptor = try openVerifiedParent()
        defer { _ = close(parentDescriptor) }
        let descriptor = openat(
            parentDescriptor,
            Self.snapshotName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        defer { _ = close(descriptor) }
        let bytes = try readVerifiedSnapshot(descriptor)
        let envelope: ConfigurationProfilesSnapshotEnvelope
        do {
            envelope = try JSONDecoder().decode(ConfigurationProfilesSnapshotEnvelope.self, from: bytes)
        } catch {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        guard Self.valid(envelope),
              let collectedAt = ISO8601DateFormatter().date(from: envelope.collectedAt),
              collectedAt <= now(),
              now().timeIntervalSince(collectedAt) <= Self.maximumSnapshotAge
        else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        return envelope.profiles
    }

    package static func decodeNativeOutput(_ bytes: Data) throws -> [ConfigurationProfilesSnapshotRecord] {
        guard bytes.count <= maximumRawOutputBytes,
              let root = try PropertyListSerialization.propertyList(
                from: bytes,
                options: [],
                format: nil
              ) as? [String: Any]
        else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        var records: [ConfigurationProfilesSnapshotRecord] = []
        for (key, scope) in [
            ("_computerlevel", ConfigurationProfileScopeV1.device),
            ("_userlevel", ConfigurationProfileScopeV1.user),
        ] {
            guard let profiles = root[key] as? [Any] else { continue }
            for profile in profiles {
                guard let dictionary = profile as? [String: Any],
                      let identifier = nonempty(dictionary["ProfileIdentifier"] as? String),
                      let uuid = nonempty(dictionary["ProfileUUID"] as? String),
                      let canonicalUUID = UUID(uuidString: uuid)?.uuidString.lowercased()
                else {
                    throw ConfigurationProfilesSnapshotError.unavailable
                }
                let installedAt: String?
                if let nativeDate = nonempty(dictionary["ProfileInstallDate"] as? String) {
                    guard let date = nativeProfileDate(nativeDate) else {
                        throw ConfigurationProfilesSnapshotError.unavailable
                    }
                    installedAt = timestamp(date)
                } else {
                    installedAt = nil
                }
                records.append(ConfigurationProfilesSnapshotRecord(
                    identifier: identifier,
                    uuid: canonicalUUID,
                    displayName: nonempty(dictionary["ProfileDisplayName"] as? String),
                    organization: nonempty(dictionary["ProfileOrganization"] as? String),
                    installedAt: installedAt,
                    scope: scope
                ))
            }
        }
        guard valid(ConfigurationProfilesSnapshotEnvelope(collectedAt: timestamp(Date()), profiles: records)) else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        return records
    }

    private func writeAtomically(_ bytes: Data) throws {
        let parentDescriptor = try openVerifiedParent()
        defer { _ = close(parentDescriptor) }
        let temporaryName = Self.temporaryPrefix + UUID().uuidString.lowercased() + ".tmp"
        let descriptor = openat(
            parentDescriptor,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IRGRP
        )
        guard descriptor >= 0 else { throw ConfigurationProfilesSnapshotError.unavailable }
        defer {
            _ = close(descriptor)
            _ = unlinkat(parentDescriptor, temporaryName, 0)
        }
        guard fchown(descriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(descriptor, S_IRUSR | S_IRGRP) == 0,
              try isVerifiedSnapshot(descriptor, expectedSize: 0)
        else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        try writeAll(bytes, to: descriptor)
        guard fsync(descriptor) == 0,
              try isVerifiedSnapshot(descriptor, expectedSize: bytes.count),
              renameat(parentDescriptor, temporaryName, parentDescriptor, Self.snapshotName) == 0,
              fsync(parentDescriptor) == 0
        else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
    }

    private func openVerifiedParent() throws -> Int32 {
        if parentDirectory == Self.parentDirectory {
            return try openPackagedParent()
        }
        let descriptor = open(parentDirectory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw ConfigurationProfilesSnapshotError.unavailable }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedOwnerID,
              status.st_gid == expectedParentGroupID,
              (status.st_mode & 0o7777) == (S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH)
        else {
            _ = close(descriptor)
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        return descriptor
    }

    private func openPackagedParent() throws -> Int32 {
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw ConfigurationProfilesSnapshotError.unavailable }
        for component in ["Library", "Application Support", "BrewMDM"] {
            let child = openat(
                descriptor,
                component,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            _ = close(descriptor)
            guard child >= 0 else { throw ConfigurationProfilesSnapshotError.unavailable }
            descriptor = child
            var status = stat()
            let isFinalComponent = component == "BrewMDM"
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFDIR,
                  status.st_uid == 0,
                  (status.st_mode & (S_IWGRP | S_IWOTH)) == 0,
                  !isFinalComponent || (
                    status.st_gid == 0
                    && (status.st_mode & 0o7777) == (S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH)
                  )
            else {
                _ = close(descriptor)
                throw ConfigurationProfilesSnapshotError.unavailable
            }
        }
        return descriptor
    }

    private func readVerifiedSnapshot(_ descriptor: Int32) throws -> Data {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              try isVerifiedSnapshot(descriptor, expectedSize: nil),
              status.st_size > 0,
              status.st_size <= off_t(DeviceFactsLimitsV1.outerIngressBytes)
        else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        return try readAll(descriptor, maximumBytes: Int(status.st_size))
    }

    private func isVerifiedSnapshot(_ descriptor: Int32, expectedSize: Int?) throws -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        return (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & 0o7777) == (S_IRUSR | S_IRGRP)
            && status.st_nlink == 1
            && status.st_size >= 0
            && status.st_size <= off_t(DeviceFactsLimitsV1.outerIngressBytes)
            && (expectedSize.map { status.st_size == $0 } ?? true)
    }

    private static func valid(_ envelope: ConfigurationProfilesSnapshotEnvelope) -> Bool {
        guard ISO8601DateFormatter().date(from: envelope.collectedAt) != nil,
              envelope.profiles.count <= Int(DeviceFactsLimitsV1.maximumConfigurationProfiles)
        else {
            return false
        }
        var unique = Set<String>()
        return envelope.profiles.allSatisfy { profile in
            guard !profile.identifier.isEmpty,
                  profile.identifier.utf8.count <= Int(DeviceFactsLimitsV1.profileIdentifierUtf8Bytes),
                  let canonicalUUID = UUID(uuidString: profile.uuid)?.uuidString.lowercased(),
                  profile.uuid == canonicalUUID,
                  profile.uuid.utf8.count <= Int(DeviceFactsLimitsV1.profileUuidUtf8Bytes),
                  profile.displayName.map({ !$0.isEmpty && $0.utf8.count <= Int(DeviceFactsLimitsV1.profileDisplayNameUtf8Bytes) }) ?? true,
                  profile.organization.map({ !$0.isEmpty && $0.utf8.count <= Int(DeviceFactsLimitsV1.profileOrganizationUtf8Bytes) }) ?? true,
                  profile.installedAt.map({ ISO8601DateFormatter().date(from: $0) != nil }) ?? true
            else {
                return false
            }
            return unique.insert(profile.scope.rawValue + "\u{0}" + profile.uuid).inserted
        }
    }

    private static func serviceAccountGroupID() -> gid_t {
        guard let account = getpwnam("brewmdm") else { return gid_t.max }
        return account.pointee.pw_gid
    }

    private static func runProfilesCommand() throws -> Data {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let sink = BoundedDataSink(maximumBytes: maximumRawOutputBytes)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/profiles")
        process.arguments = ["-C", "-o", "stdout-xml"]
        process.environment = [:]
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        let stdoutDrainer = Thread { drain(stdout.fileHandleForReading, sink: sink) }
        let stderrDrainer = Thread { drain(stderr.fileHandleForReading, sink: nil) }
        stdoutDrainer.start()
        stderrDrainer.start()
        let deadline = Date().addingTimeInterval(commandDeadline)
        while process.isRunning, Date() < deadline, !sink.exceeded {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(terminationGrace)
            while process.isRunning, Date() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        while !stdoutDrainer.isFinished || !stderrDrainer.isFinished {
            Thread.sleep(forTimeInterval: 0.001)
        }
        guard !sink.exceeded, process.terminationStatus == 0 else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        return sink.data
    }
}

package enum ConfigurationProfilesSnapshotError: Error, Equatable, Sendable { case unavailable }

private struct ConfigurationProfilesSnapshotEnvelope: Codable, Sendable {
    let collectedAt: String
    let profiles: [ConfigurationProfilesSnapshotRecord]
}

private final class BoundedDataSink: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var storage = Data()
    private var exceededStorage = false

    init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

    var data: Data { lock.withLock { storage } }
    var exceeded: Bool { lock.withLock { exceededStorage } }

    func append(_ bytes: Data) {
        lock.withLock {
            guard !exceededStorage else { return }
            guard storage.count <= maximumBytes - bytes.count else {
                exceededStorage = true
                return
            }
            storage.append(bytes)
        }
    }
}

private func drain(_ handle: FileHandle, sink: BoundedDataSink?) {
    while true {
        let bytes = handle.availableData
        guard !bytes.isEmpty else { return }
        sink?.append(bytes)
    }
}

private func readAll(_ descriptor: Int32, maximumBytes: Int) throws -> Data {
    var output = Data()
    var buffer = [UInt8](repeating: 0, count: min(maximumBytes, 32 * 1024))
    while true {
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        guard count >= 0, output.count <= maximumBytes - count else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        if count == 0 { return output }
        output.append(buffer, count: count)
    }
}

private func writeAll(_ bytes: Data, to descriptor: Int32) throws {
    try bytes.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress else {
            throw ConfigurationProfilesSnapshotError.unavailable
        }
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw ConfigurationProfilesSnapshotError.unavailable }
            offset += count
        }
    }
}

private func nonempty(_ value: String?) -> String? {
    guard let value, !value.isEmpty else { return nil }
    return value
}

private func nativeProfileDate(_ value: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZ"
    return formatter.date(from: value)
}

private func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
}
