import BrewMDMProtocol
import Darwin
import Foundation
import IOKit

public enum MacOSDeviceFactsCollectorError: Error, Equatable, Sendable {
    case unavailable
}

package struct DeviceFactsHostProbe: Sendable {
    package static let storageResourceKeys: Set<URLResourceKey> = [
        .volumeTotalCapacityKey,
        .volumeAvailableCapacityKey,
    ]

    package let now: @Sendable () throws -> Date
    package let operatingSystem: @Sendable () throws -> (version: String, build: String)
    package let modelIdentifier: @Sendable () throws -> String?
    package let marketingName: @Sendable () throws -> String?
    package let architecture: @Sendable () throws -> DeviceArchitectureV1
    package let chip: @Sendable () throws -> String?
    package let physicalMemoryBytes: @Sendable () throws -> UInt64?
    package let storage: @Sendable () throws -> (capacity: UInt64?, free: UInt64?)
    package let uptimeSeconds: @Sendable () throws -> UInt64?
    package let locale: @Sendable () throws -> String?
    package let timeZone: @Sendable () throws -> String?
    package let serialNumber: @Sendable () throws -> String?
    package let systemIntegrityProtectionEnabled: @Sendable () throws -> Bool?
    package let fileVaultEnabled: @Sendable () throws -> Bool?
    package let gatekeeperEnabled: @Sendable () throws -> Bool?
    package let firewallEnabled: @Sendable () throws -> Bool?
    package let secureBoot: @Sendable () throws -> SecureBootStateV1?
    package let xprotectVersion: @Sendable () throws -> String?
    package let daemonPrivacyGrants: @Sendable () throws -> DaemonPrivacyGrantsPayload
    package let configurationProfiles: @Sendable () throws -> [ConfigurationProfilesSnapshotRecord]?

    package init(
        now: @escaping @Sendable () throws -> Date,
        operatingSystem: @escaping @Sendable () throws -> (version: String, build: String),
        modelIdentifier: @escaping @Sendable () throws -> String?,
        marketingName: @escaping @Sendable () throws -> String?,
        architecture: @escaping @Sendable () throws -> DeviceArchitectureV1,
        chip: @escaping @Sendable () throws -> String?,
        physicalMemoryBytes: @escaping @Sendable () throws -> UInt64?,
        storage: @escaping @Sendable () throws -> (capacity: UInt64?, free: UInt64?),
        uptimeSeconds: @escaping @Sendable () throws -> UInt64?,
        locale: @escaping @Sendable () throws -> String?,
        timeZone: @escaping @Sendable () throws -> String?,
        serialNumber: @escaping @Sendable () throws -> String?,
        systemIntegrityProtectionEnabled: @escaping @Sendable () throws -> Bool?,
        fileVaultEnabled: @escaping @Sendable () throws -> Bool?,
        gatekeeperEnabled: @escaping @Sendable () throws -> Bool?,
        firewallEnabled: @escaping @Sendable () throws -> Bool?,
        secureBoot: @escaping @Sendable () throws -> SecureBootStateV1?,
        xprotectVersion: @escaping @Sendable () throws -> String?,
        daemonPrivacyGrants: @escaping @Sendable () throws -> DaemonPrivacyGrantsPayload,
        configurationProfiles: @escaping @Sendable () throws -> [ConfigurationProfilesSnapshotRecord]?
    ) {
        self.now = now
        self.operatingSystem = operatingSystem
        self.modelIdentifier = modelIdentifier
        self.marketingName = marketingName
        self.architecture = architecture
        self.chip = chip
        self.physicalMemoryBytes = physicalMemoryBytes
        self.storage = storage
        self.uptimeSeconds = uptimeSeconds
        self.locale = locale
        self.timeZone = timeZone
        self.serialNumber = serialNumber
        self.systemIntegrityProtectionEnabled = systemIntegrityProtectionEnabled
        self.fileVaultEnabled = fileVaultEnabled
        self.gatekeeperEnabled = gatekeeperEnabled
        self.firewallEnabled = firewallEnabled
        self.secureBoot = secureBoot
        self.xprotectVersion = xprotectVersion
        self.daemonPrivacyGrants = daemonPrivacyGrants
        self.configurationProfiles = configurationProfiles
    }
}

public struct MacOSDeviceFactsCollector: Sendable {
    private let probe: DeviceFactsHostProbe

    public init() { probe = .live }
    package init(probe: DeviceFactsHostProbe) { self.probe = probe }

    public func collect() throws -> DeviceFactsV1 {
        let now = try probe.now()
        let os = try probe.operatingSystem()
        let storage = try probe.storage()
        let uptime = try probe.uptimeSeconds()
        let payload = DeviceFactsPayload(
            hashRevision: "brewmdm.device-facts/v1",
            collectedAt: Self.timestamp(now),
            operatingSystem: .init(name: "macOS", version: os.version, build: os.build),
            hardware: .init(
                modelIdentifier: try probe.modelIdentifier(), marketingName: try probe.marketingName(),
                architecture: try probe.architecture(), chip: try probe.chip(),
                physicalMemoryBytes: try probe.physicalMemoryBytes(), storageCapacityBytes: storage.capacity,
                storageFreeBytes: storage.free, serialNumber: try probe.serialNumber()
            ),
            runtime: .init(
                uptimeSeconds: uptime,
                lastBootAt: uptime.map { Self.timestamp(now.addingTimeInterval(-TimeInterval($0))) },
                locale: try probe.locale(), timeZone: try probe.timeZone()
            ),
            security: .init(
                systemIntegrityProtectionEnabled: try probe.systemIntegrityProtectionEnabled(),
                fileVaultEnabled: try probe.fileVaultEnabled(), gatekeeperEnabled: try probe.gatekeeperEnabled(),
                firewallEnabled: try probe.firewallEnabled(), secureBoot: try probe.secureBoot(),
                xprotectVersion: try probe.xprotectVersion(), daemonPrivacyGrants: try probe.daemonPrivacyGrants()
            ),
            configurationProfiles: try probe.configurationProfiles()?.map(DeviceFactsPayload.ConfigurationProfile.init)
        )
        do {
            return try DeviceFactsProtocolV1.decode(JSONEncoder().encode(payload))
        } catch {
            throw MacOSDeviceFactsCollectorError.unavailable
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

private struct DeviceFactsPayload: Encodable {
    let hashRevision, collectedAt: String
    let operatingSystem: OperatingSystem
    let hardware: Hardware
    let runtime: Runtime
    let security: Security
    let configurationProfiles: [ConfigurationProfile]?
    struct OperatingSystem: Encodable { let name, version, build: String }
    struct Hardware: Encodable {
        let modelIdentifier, marketingName: String?
        let architecture: DeviceArchitectureV1
        let chip: String?
        let physicalMemoryBytes, storageCapacityBytes, storageFreeBytes: UInt64?
        let serialNumber: String?
    }
    struct Runtime: Encodable { let uptimeSeconds: UInt64?; let lastBootAt, locale, timeZone: String? }
    struct Security: Encodable {
        let systemIntegrityProtectionEnabled, fileVaultEnabled, gatekeeperEnabled, firewallEnabled: Bool?
        let secureBoot: SecureBootStateV1?
        let xprotectVersion: String?
        let daemonPrivacyGrants: DaemonPrivacyGrantsPayload
    }
    struct ConfigurationProfile: Encodable {
        let record: ConfigurationProfilesSnapshotRecord

        init(_ record: ConfigurationProfilesSnapshotRecord) { self.record = record }

        enum CodingKeys: String, CodingKey {
            case identifier, uuid, displayName, organization, installedAt, scope
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(record.identifier, forKey: .identifier)
            try container.encode(record.uuid, forKey: .uuid)
            try container.encode(record.displayName, forKey: .displayName)
            try container.encode(record.organization, forKey: .organization)
            try container.encode(record.installedAt, forKey: .installedAt)
            try container.encode(record.scope, forKey: .scope)
        }
    }
}

private extension DeviceFactsHostProbe {
    static var live: Self {
        Self(
            now: { Date() },
            operatingSystem: {
                let version = ProcessInfo.processInfo.operatingSystemVersion
                let versionText = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
                guard let build = fixedCommand("/usr/bin/sw_vers", ["-buildVersion"]) else { throw MacOSDeviceFactsCollectorError.unavailable }
                return (versionText, build)
            },
            modelIdentifier: { sysctlString("hw.model") },
            marketingName: { field("Model Name", in: fixedCommand("/usr/sbin/system_profiler", ["SPHardwareDataType", "-detailLevel", "mini"])) },
            architecture: {
                #if arch(arm64)
                return .arm64
                #elseif arch(x86_64)
                return .x86_64
                #else
                throw MacOSDeviceFactsCollectorError.unavailable
                #endif
            },
            chip: {
                let output = fixedCommand("/usr/sbin/system_profiler", ["SPHardwareDataType", "-detailLevel", "mini"])
                return field("Chip", in: output) ?? field("Processor Name", in: output)
            },
            physicalMemoryBytes: { ProcessInfo.processInfo.physicalMemory },
            storage: {
                let values = try URL(fileURLWithPath: "/", isDirectory: true).resourceValues(forKeys: storageResourceKeys)
                return (values.volumeTotalCapacity.map(UInt64.init), values.volumeAvailableCapacity.map(UInt64.init))
            },
            uptimeSeconds: { UInt64(ProcessInfo.processInfo.systemUptime) },
            locale: { nonempty(Locale.current.identifier) },
            timeZone: { nonempty(TimeZone.current.identifier) },
            serialNumber: { platformSerialNumber() },
            systemIntegrityProtectionEnabled: { fixedCommand("/usr/bin/csrutil", ["status"])?.localizedCaseInsensitiveContains("enabled") },
            fileVaultEnabled: { fixedCommand("/usr/bin/fdesetup", ["status"])?.localizedCaseInsensitiveContains("FileVault is On") },
            gatekeeperEnabled: { fixedCommand("/usr/sbin/spctl", ["--status"])?.localizedCaseInsensitiveContains("assessments enabled") },
            firewallEnabled: { fixedCommand("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"])?.localizedCaseInsensitiveContains("enabled") },
            secureBoot: {
                guard let value = field("Secure Boot", in: fixedCommand("/usr/sbin/system_profiler", ["SPiBridgeDataType", "-detailLevel", "mini"]))?.lowercased() else { return nil }
                if value.contains("full") { return .full }
                if value.contains("medium") || value.contains("reduced") { return .medium }
                if value.contains("none") || value.contains("permissive") { return SecureBootStateV1.none }
                return nil
            },
            xprotectVersion: {
                for path in ["/Library/Apple/System/Library/CoreServices/XProtect.bundle", "/System/Library/CoreServices/XProtect.bundle"] {
                    if let version = Bundle(path: path)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty { return version }
                }
                return nil
            },
            daemonPrivacyGrants: {
                DaemonPrivacyGrantsPayload(
                    fullDiskAccess: DaemonPrivacyGrantProbe.liveFullDiskAccess(),
                    appManagement: .undetermined
                )
            },
            configurationProfiles: {
                try? ConfigurationProfilesSnapshot().readFresh()
            }
        )
    }
}

private func fixedCommand(_ executable: String, _ arguments: [String]) -> String? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return nil }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return nonempty(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

private func field(_ name: String, in output: String?) -> String? {
    output?.split(separator: "\n").compactMap { line -> String? in
        let parts = line.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == name else { return nil }
        return nonempty(parts[1].trimmingCharacters(in: .whitespaces))
    }.first
}

private func nonempty(_ value: String) -> String? { value.isEmpty ? nil : value }

private func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
    return bytes.withUnsafeBufferPointer { nonempty(String(cString: $0.baseAddress!)) }
}

private func platformSerialNumber() -> String? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, "IOPlatformSerialNumber" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
}
