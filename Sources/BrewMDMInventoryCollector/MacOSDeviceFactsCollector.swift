import BrewMDMProtocol
import Darwin
import Foundation
import IOKit
import Synchronization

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
    package let commandLineTools: @Sendable () -> CommandLineToolsProbe.Observation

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
        configurationProfiles: @escaping @Sendable () throws -> [ConfigurationProfilesSnapshotRecord]?,
        commandLineTools: @escaping @Sendable () -> CommandLineToolsProbe.Observation = {
            .init(state: .undetermined, version: nil, path: nil)
        }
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
        self.commandLineTools = commandLineTools
    }
}

public struct MacOSDeviceFactsCollector: Sendable {
    /// A probe for one collection, so that nothing one pass read is reused by the next.
    private let makeProbe: @Sendable () -> DeviceFactsHostProbe

    public init() { makeProbe = { .live(command: { fixedCommand($0, $1) }) } }
    package init(probe: DeviceFactsHostProbe) { makeProbe = { probe } }
    /// The live probes, with the commands they run answered by the caller.
    package init(command: @escaping @Sendable (String, [String]) -> String?) {
        makeProbe = { .live(command: command) }
    }

    public func collect() throws -> DeviceFactsV1 {
        let payload = try collectPayload(hashRevision: "brewmdm.device-facts/v1")
        do {
            return try DeviceFactsProtocolV1.decode(JSONEncoder().encode(payload))
        } catch {
            throw MacOSDeviceFactsCollectorError.unavailable
        }
    }

    package func collectMacOSV4() throws -> DeviceFactsV4 {
        // This Mac collector has no observations of the two Homebrew prefixes.
        let payload = try collectPayload(
            hashRevision: "brewmdm.device-facts/v4",
            platform: .macos,
            commandLineTools: { $0.commandLineTools().fleetFacts }
        )
        do {
            return try DeviceFactsProtocolV4.decode(JSONEncoder().encode(payload))
        } catch {
            throw MacOSDeviceFactsCollectorError.unavailable
        }
    }

    private func collectPayload(
        hashRevision: String,
        platform: DeviceFactsPlatformV4? = nil,
        commandLineTools: (DeviceFactsHostProbe) -> CommandLineToolsV4? = { _ in nil }
    ) throws -> DeviceFactsPayload {
        let probe = makeProbe()
        let now = try probe.now()
        let os = try probe.operatingSystem()
        let storage = try probe.storage()
        let uptime = try probe.uptimeSeconds()
        return DeviceFactsPayload(
            hashRevision: hashRevision,
            platform: platform,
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
            configurationProfiles: try probe.configurationProfiles()?.map(DeviceFactsPayload.ConfigurationProfile.init),
            commandLineTools: commandLineTools(probe)
        )
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

private extension CommandLineToolsProbe.Observation {
    var fleetFacts: CommandLineToolsV4 {
        switch state {
        case .installed:
            // Only the standalone installation is in scope.
            .init(state: .installed, version: version, path: CommandLineToolsV4.installedPath)
        case .notInstalled:
            .init(state: .notInstalled, version: nil, path: nil)
        case .incomplete:
            .init(state: .incomplete, version: nil, path: nil)
        case .undetermined:
            .init(state: .undetermined, version: nil, path: nil)
        }
    }
}

// These keys are required even when the daemon has no observation. Optional
// blocks without this wrapper (for example profiles) are omitted when unavailable.
@propertyWrapper
private struct RequiredNullable<Value: Encodable>: Encodable {
    let wrappedValue: Value?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue {
            try container.encode(wrappedValue)
        } else {
            try container.encodeNil()
        }
    }
}

private struct DeviceFactsPayload: Encodable {
    let hashRevision: String
    let platform: DeviceFactsPlatformV4?
    let collectedAt: String
    let operatingSystem: OperatingSystem
    let hardware: Hardware
    let runtime: Runtime
    let security: Security
    let configurationProfiles: [ConfigurationProfile]?
    let commandLineTools: CommandLineToolsV4?
    struct OperatingSystem: Encodable { let name, version, build: String }
    struct Hardware: Encodable {
        @RequiredNullable var modelIdentifier: String?
        @RequiredNullable var marketingName: String?
        let architecture: DeviceArchitectureV1
        @RequiredNullable var chip: String?
        @RequiredNullable var physicalMemoryBytes: UInt64?
        @RequiredNullable var storageCapacityBytes: UInt64?
        @RequiredNullable var storageFreeBytes: UInt64?
        @RequiredNullable var serialNumber: String?
    }
    struct Runtime: Encodable {
        @RequiredNullable var uptimeSeconds: UInt64?
        @RequiredNullable var lastBootAt: String?
        @RequiredNullable var locale: String?
        @RequiredNullable var timeZone: String?
    }
    struct Security: Encodable {
        @RequiredNullable var systemIntegrityProtectionEnabled: Bool?
        @RequiredNullable var fileVaultEnabled: Bool?
        @RequiredNullable var gatekeeperEnabled: Bool?
        @RequiredNullable var firewallEnabled: Bool?
        @RequiredNullable var secureBoot: SecureBootStateV1?
        @RequiredNullable var xprotectVersion: String?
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

/// Runs its command for the first caller and gives the later ones the same answer.
private final class OncePerPass: Sendable {
    private let answer = Mutex<String??>(nil)

    func value(_ run: @Sendable () -> String?) -> String? {
        answer.withLock { answer in
            if let answer { return answer }
            let value = run()
            answer = .some(value)
            return value
        }
    }
}

private extension DeviceFactsHostProbe {
    static func live(command: @escaping @Sendable (String, [String]) -> String?) -> Self {
        // The model name and the chip come from one report.
        let hardwareReport = OncePerPass()
        let hardware: @Sendable () -> String? = {
            hardwareReport.value { command("/usr/sbin/system_profiler", ["SPHardwareDataType", "-detailLevel", "mini"]) }
        }
        return Self(
            now: { Date() },
            operatingSystem: {
                let version = ProcessInfo.processInfo.operatingSystemVersion
                let versionText = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
                guard let build = command("/usr/bin/sw_vers", ["-buildVersion"]) else { throw MacOSDeviceFactsCollectorError.unavailable }
                return (versionText, build)
            },
            modelIdentifier: { sysctlString("hw.model") },
            marketingName: { field("Model Name", in: hardware()) },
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
                let output = hardware()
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
            systemIntegrityProtectionEnabled: { DeviceFactsSecurityStatus.sip.parse(command("/usr/bin/csrutil", ["status"])) },
            fileVaultEnabled: { DeviceFactsSecurityStatus.fileVault.parse(command("/usr/bin/fdesetup", ["status"])) },
            gatekeeperEnabled: { DeviceFactsSecurityStatus.gatekeeper.parse(command("/usr/sbin/spctl", ["--status"])) },
            firewallEnabled: { DeviceFactsSecurityStatus.firewall.parse(command("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"])) },
            secureBoot: {
                DeviceFactsSecurityStatus.secureBoot(field("Secure Boot", in: command("/usr/sbin/system_profiler", ["SPiBridgeDataType", "-detailLevel", "mini"])))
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
            },
            commandLineTools: { CommandLineToolsProbe.collectForDeviceFacts() }
        )
    }
}

package enum DeviceFactsSecurityStatus {
    case sip, fileVault, gatekeeper, firewall

    package func parse(_ output: String?) -> Bool? {
        guard let line = output?.split(whereSeparator: \.isNewline).first else { return nil }
        // A successful command with an unexpected reply says nothing about state.
        switch (self, line.trimmingCharacters(in: .whitespaces).lowercased()) {
        case (.sip, "system integrity protection status: enabled."),
             (.fileVault, "filevault is on."),
             (.gatekeeper, "assessments enabled"),
             (.firewall, "firewall is enabled."),
             (.firewall, "firewall is enabled. (state = 1)"),
             (.firewall, "firewall is enabled. (state = 2)"):
            return true
        case (.sip, "system integrity protection status: disabled."),
             (.fileVault, "filevault is off."),
             (.gatekeeper, "assessments disabled"),
             (.firewall, "firewall is disabled."),
             (.firewall, "firewall is disabled. (state = 0)"):
            return false
        default:
            return nil
        }
    }

    package static func secureBoot(_ value: String?) -> SecureBootStateV1? {
        switch value?.lowercased() {
        case "full", "full security": return .full
        case "medium", "medium security": return .medium
        case "none", "no security": return SecureBootStateV1.none
        default: return nil
        }
    }
}

/// Runs one probe and reads its output, standard error included, while it runs. A probe that
/// takes too long, or prints too much, leaves its fact unknown.
func fixedCommand(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) -> String? {
    guard let result = DarwinAppObservationProcessRunner(mergesStandardError: true).run(
        executablePath: executable, arguments: arguments, maximumBytes: 1 << 20, timeout: timeout
    ), result.exitStatus == 0, !result.truncated, !result.timedOut,
        let text = String(bytes: result.stdout, encoding: .utf8)
    else { return nil }
    return nonempty(text.trimmingCharacters(in: .whitespacesAndNewlines))
}

func field(_ name: String, in output: String?) -> String? {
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

/// The serial number in the IORegistry platform expert entry, which needs no privilege to read.
package func platformSerialNumber() -> String? { platformExpertString("IOPlatformSerialNumber") }

/// The hardware UUID from the same entry. An Apple silicon Mac checks in to MDM with this value.
/// Its DeviceInformation reply names the provisioning UDID instead.
package func platformHardwareUUID() -> String? { platformExpertString("IOPlatformUUID") }

private func platformExpertString(_ key: String) -> String? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
}
