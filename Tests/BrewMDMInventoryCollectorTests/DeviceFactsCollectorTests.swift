import BrewMDMProtocol
import Foundation
import Synchronization
import Testing
@testable import BrewMDMInventoryCollector

@Test("device facts storage means currently free bytes on the root data volume")
func deviceFactsStorageSemantics() {
    #expect(DeviceFactsHostProbe.storageResourceKeys == [
        .volumeTotalCapacityKey,
        .volumeAvailableCapacityKey,
    ])
    #expect(!DeviceFactsHostProbe.storageResourceKeys.contains(.volumeAvailableCapacityForImportantUsageKey))
    #expect(!DeviceFactsHostProbe.storageResourceKeys.contains(.volumeAvailableCapacityForOpportunisticUsageKey))
}

@Test("device facts collector reads and maps host facts instead of replaying a fixture")
func deviceFactsCollectorReadsHostFacts() throws {
    let now = Date(timeIntervalSince1970: 1_786_444_800)
    let probe = DeviceFactsHostProbe(
        now: { now },
        operatingSystem: { ("25.0", "25A100") },
        modelIdentifier: { "Mac15,6" },
        marketingName: { "MacBook Pro" },
        architecture: { .arm64 },
        chip: { "Apple M3 Pro" },
        physicalMemoryBytes: { 18_000_000_000 },
        storage: { (1_000_000_000_000, 500_000_000_000) },
        uptimeSeconds: { 3_600 },
        locale: { "en_GB" },
        timeZone: { "Europe/London" },
        serialNumber: { "SERIAL123" },
        systemIntegrityProtectionEnabled: { true },
        fileVaultEnabled: { true },
        gatekeeperEnabled: { true },
        firewallEnabled: { false },
        secureBoot: { .full },
        xprotectVersion: { "5294" },
        daemonPrivacyGrants: {
            DaemonPrivacyGrantsPayload(fullDiskAccess: .granted, appManagement: .undetermined)
        },
        configurationProfiles: {
            [
                ConfigurationProfilesSnapshotRecord(
                    identifier: "com.example.device",
                    uuid: "f69f0000-0000-4000-8000-000000000001",
                    displayName: "Example device profile",
                    organization: nil,
                    installedAt: "2026-08-11T09:04:54Z",
                    scope: .device
                ),
            ]
        }
    )
    let facts = try MacOSDeviceFactsCollector(probe: probe).collect()
    #expect(facts.operatingSystem.version == "25.0")
    #expect(facts.operatingSystem.build == "25A100")
    #expect(facts.hardware.modelIdentifier == "Mac15,6")
    #expect(facts.hardware.serialNumber == "SERIAL123")
    #expect(facts.hardware.storageFreeBytes == 500_000_000_000)
    #expect(facts.runtime.lastBootAt == "2026-08-11T09:40:00Z")
    #expect(facts.security.systemIntegrityProtectionEnabled == true)
    #expect(facts.security.secureBoot == .full)
    #expect(facts.security.daemonPrivacyGrants?.fullDiskAccess == .granted)
    #expect(facts.security.daemonPrivacyGrants?.appManagement == .undetermined)
    #expect(facts.configurationProfiles?.map(\.identifier) == ["com.example.device"])
}

@Test("ambiguous and unreadable security replies never mean disabled or enabled")
func macOSFactsSecurityStatusNeedsAnObservation() {
    let sip = DeviceFactsSecurityStatus.sip
    #expect(sip.parse("System Integrity Protection status: enabled.") == true)
    #expect(sip.parse("System Integrity Protection status: disabled.") == false)
    #expect(sip.parse("System Integrity Protection status: unknown (Custom Configuration).\nDebugging Restrictions: enabled") == nil)
    #expect(DeviceFactsSecurityStatus.fileVault.parse("FileVault is Off.") == false)
    #expect(DeviceFactsSecurityStatus.fileVault.parse("FileVault status is unavailable.") == nil)
    #expect(DeviceFactsSecurityStatus.gatekeeper.parse("assessments disabled") == false)
    #expect(DeviceFactsSecurityStatus.gatekeeper.parse(nil) == nil)
    #expect(DeviceFactsSecurityStatus.firewall.parse("Firewall is enabled. (State = 1)") == true)
    #expect(DeviceFactsSecurityStatus.firewall.parse("Firewall is disabled. (State = 0)") == false)
    #expect(DeviceFactsSecurityStatus.secureBoot("Full Security") == .full)
    #expect(DeviceFactsSecurityStatus.secureBoot("Reduced Security") == nil)
}

@Test("the platform hardware UUID is the one the kernel reports")
func platformHardwareUUIDMatchesTheKernel() throws {
    var bytes = [UInt8](repeating: 0, count: 16)
    var wait = timespec(tv_sec: 1, tv_nsec: 0)
    try #require(gethostuuid(&bytes, &wait) == 0)
    #expect(platformHardwareUUID()?.uppercased() == NSUUID(uuidBytes: bytes).uuidString)
}

@Test("live device facts collector reads the macOS host")
func liveDeviceFactsCollectorReadsHost() throws {
    // Some CI runners (notably the macOS jobs' VM, which cannot supply real
    // host facts such as `sw_vers`/`system_profiler`/IOPlatformSerialNumber
    // output) make `MacOSDeviceFactsCollector().collect()` throw
    // `.unavailable`. That is a genuine "this host cannot answer" signal,
    // not a bug, so record it as a known issue and stop rather than fail.
    // `matching:` only recognises that exact error — any other thrown error,
    // or any `#expect` failure once facts *were* returned, is not matched
    // and still fails the test for real.
    try withKnownIssue(
        "this runner cannot supply real host facts (e.g. a CI VM without sw_vers/system_profiler/IOPlatformSerialNumber)",
        isIntermittent: true
    ) {
        let facts = try MacOSDeviceFactsCollector().collect()
        #expect(!facts.operatingSystem.version.isEmpty)
        #expect(!facts.operatingSystem.build.isEmpty)
        #expect(facts.hardware.modelIdentifier != nil)
        #expect(facts.hardware.physicalMemoryBytes != nil)
        #expect(facts.hardware.storageCapacityBytes != nil)
        #expect(facts.hardware.serialNumber != nil)
        #expect(facts.runtime.uptimeSeconds != nil)
        #expect(facts.runtime.locale != nil)
        #expect(facts.runtime.timeZone != nil)
    } matching: { issue in
        (issue.error as? MacOSDeviceFactsCollectorError) == .unavailable
    }
}

@Test("one collection asks for the hardware report once, and the next one asks again")
func hardwareReportIsReadOncePerCollection() throws {
    let commands = CommandLog()
    let collector = MacOSDeviceFactsCollector(command: { executable, arguments in
        commands.record(executable, arguments)
    })

    let facts = try collector.collect()

    #expect(facts.hardware.marketingName == "Synthetic Mac")
    #expect(facts.hardware.chip == "Synthetic Chip")
    let pass = [
        "sw_vers -buildVersion", "system_profiler SPHardwareDataType -detailLevel mini", "csrutil status",
        "fdesetup status", "spctl --status", "socketfilterfw --getglobalstate",
        "system_profiler SPiBridgeDataType -detailLevel mini",
    ]
    #expect(commands.seen.sorted() == pass.sorted())
    _ = try collector.collect()
    #expect(commands.seen.sorted() == (pass + pass).sorted())
}

@Test("a probe reads more output than a pipe holds, from both streams")
func probeDrainsWhileItRuns() {
    let script = #"for stream in 1 2; do /usr/bin/head -c 200000 /dev/zero | /usr/bin/tr '\0' a >&$stream; done"#
    #expect(fixedCommand("/bin/sh", ["-c", script])?.utf8.count == 400_000)
}

@Test("a probe that outlives its time limit, or fails, gives nothing")
func probeIsBounded() {
    let clock = ContinuousClock()
    let started = clock.now
    #expect(fixedCommand("/bin/sh", ["-c", "echo partial; exec /bin/sleep 60"], timeout: 1) == nil)
    #expect(clock.now - started < .seconds(20))
    #expect(fixedCommand("/bin/sh", ["-c", "echo partial; exit 1"]) == nil)
}

@Test("a probe that prints more than 1 MiB gives nothing")
func probeOutputIsCapped() {
    let limit = 1 << 20
    func output(_ count: Int) -> String? {
        fixedCommand("/bin/sh", ["-c", #"/usr/bin/head -c \#(count) /dev/zero | /usr/bin/tr '\0' a"#])
    }
    #expect(output(limit)?.utf8.count == limit)
    #expect(output(limit + 1) == nil)
}

private final class CommandLog: Sendable {
    private let lines = Mutex<[String]>([])
    var seen: [String] { lines.withLock { $0 } }

    func record(_ executable: String, _ arguments: [String]) -> String? {
        let name = URL(filePath: executable).lastPathComponent
        lines.withLock { $0.append(([name] + arguments).joined(separator: " ")) }
        switch (name, arguments.first ?? "") {
        case ("sw_vers", _): return "26A100"
        case ("system_profiler", "SPHardwareDataType"): return "Model Name: Synthetic Mac\nChip: Synthetic Chip"
        default: return nil
        }
    }
}
