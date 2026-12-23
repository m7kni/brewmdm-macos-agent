import Foundation
import Testing
import Darwin
@testable import BrewMDMInventoryCollector

@Test("configuration profile snapshot keeps only protocol fields from native computer-level output")
func configurationProfilesSnapshotSanitizesNativeComputerLevelOutput() throws {
    let source = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>_computerlevel</key>
      <array>
        <dict>
          <key>ProfileIdentifier</key><string>com.example.device</string>
          <key>ProfileUUID</key><string>F69F0000-0000-4000-8000-000000000001</string>
          <key>ProfileDisplayName</key><string>Example device profile</string>
          <key>ProfileInstallDate</key><string>2026-09-06 09:04:54 +0000</string>
          <key>ProfileType</key><string>Configuration</string>
          <key>ProfileItems</key><array><dict><key>PayloadContent</key><string>excluded</string></dict></array>
        </dict>
        <dict>
          <key>ProfileIdentifier</key><string>com.example.organization</string>
          <key>ProfileUUID</key><string>F69F0000-0000-4000-8000-000000000002</string>
          <key>ProfileDisplayName</key><string>Example organization profile</string>
          <key>ProfileInstallDate</key><string>2026-09-06 09:05:54 +0000</string>
          <key>ProfileOrganization</key><string>Example Org</string>
          <key>ProfileType</key><string>Configuration</string>
        </dict>
      </array>
    </dict>
    </plist>
    """.utf8)

    let profiles = try ConfigurationProfilesSnapshot.decodeNativeOutput(source)

    #expect(profiles.map(\.identifier) == ["com.example.device", "com.example.organization"])
    #expect(profiles.map(\.uuid) == [
        "f69f0000-0000-4000-8000-000000000001",
        "f69f0000-0000-4000-8000-000000000002",
    ])
    #expect(profiles.map(\.organization) == [nil, "Example Org"])
    #expect(profiles.allSatisfy { $0.scope == .device })
    #expect(profiles.map(\.installedAt) == ["2026-09-06T09:04:54Z", "2026-09-06T09:05:54Z"])
}

@Test("FDA probe reports only a successful protected-path read as granted")
func fullDiskAccessProbeUsesSuccessfulReadOnlyRead() {
    #expect(DaemonPrivacyGrantProbe.fullDiskAccess(read: {}) == .granted)
    #expect(DaemonPrivacyGrantProbe.fullDiskAccess(read: { throw SnapshotTestError.failed }) == .undetermined)
}

@Test("configuration profile snapshot accepts only a fresh root-owned regular file")
func configurationProfilesSnapshotRejectsStaleAndSymlinkedFiles() throws {
    let directory = try SnapshotTestDirectory()
    let collectedAt = try #require(ISO8601DateFormatter().date(from: "2026-09-06T09:20:00Z"))
    let snapshot = ConfigurationProfilesSnapshot(
        parentDirectory: directory.path,
        expectedOwnerID: geteuid(),
        expectedParentGroupID: getegid(),
        expectedGroupID: getegid(),
        now: { collectedAt.addingTimeInterval(14 * 60) },
        commandRunner: { throw SnapshotTestError.failed }
    )
    let path = directory.path + "/configuration-profiles.v1.json"
    try snapshotJSON(collectedAt: "2026-09-06T09:20:00Z").write(to: URL(fileURLWithPath: path))
    #expect(chmod(path, S_IRUSR | S_IRGRP) == 0)

    #expect(try snapshot.readFresh()?.map(\.identifier) == ["com.example.device"])

    let stale = ConfigurationProfilesSnapshot(
        parentDirectory: directory.path,
        expectedOwnerID: geteuid(),
        expectedParentGroupID: getegid(),
        expectedGroupID: getegid(),
        now: { collectedAt.addingTimeInterval(16 * 60) },
        commandRunner: { throw SnapshotTestError.failed }
    )
    #expect(throws: ConfigurationProfilesSnapshotError.unavailable) { try stale.readFresh() }

    try FileManager.default.removeItem(atPath: path)
    let target = directory.path + "/snapshot-target"
    try snapshotJSON(collectedAt: "2026-09-06T09:20:00Z").write(to: URL(fileURLWithPath: target))
    #expect(chmod(target, S_IRUSR | S_IRGRP) == 0)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    #expect(throws: ConfigurationProfilesSnapshotError.unavailable) { try snapshot.readFresh() }
}

@Test("a second hard link on the configuration profile snapshot is accepted, and its mode still counts")
func configurationProfilesSnapshotAcceptsSecondHardLink() throws {
    let directory = try SnapshotTestDirectory()
    let collectedAt = try #require(ISO8601DateFormatter().date(from: "2026-09-06T09:20:00Z"))
    let snapshot = ConfigurationProfilesSnapshot(
        parentDirectory: directory.path,
        expectedOwnerID: geteuid(),
        expectedParentGroupID: getegid(),
        expectedGroupID: getegid(),
        now: { collectedAt.addingTimeInterval(60) },
        commandRunner: { throw SnapshotTestError.failed }
    )
    let path = directory.path + "/configuration-profiles.v1.json"
    try snapshotJSON(collectedAt: "2026-09-06T09:20:00Z").write(to: URL(fileURLWithPath: path))
    let closed = chmod(path, S_IRUSR | S_IRGRP)
    try #require(closed == 0)
    let linked = link(path, directory.path + "/snapshot-second.json")
    try #require(linked == 0)

    let profiles = try? snapshot.readFresh()
    #expect(profiles?.map(\.identifier) == ["com.example.device"])

    let opened = chmod(path, S_IRUSR | S_IRGRP | S_IWGRP)
    try #require(opened == 0)
    #expect(throws: ConfigurationProfilesSnapshotError.unavailable) { try snapshot.readFresh() }
}

private func snapshotJSON(collectedAt: String) -> Data {
    Data("""
    {
      "collectedAt":"\(collectedAt)",
      "profiles":[{
        "identifier":"com.example.device",
        "uuid":"f69f0000-0000-4000-8000-000000000001",
        "displayName":null,
        "organization":null,
        "installedAt":null,
        "scope":"device"
      }]
    }
    """.utf8)
}

private final class SnapshotTestDirectory {
    let path: String

    init() throws {
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH) == 0
        else {
            throw SnapshotTestError.failed
        }
        path = url.path
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }
}

private enum SnapshotTestError: Error { case failed }
