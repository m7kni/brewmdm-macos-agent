import Darwin
import Foundation
import Testing
@testable import BrewMDMInventoryCollector

private final class PrefixFixture {
    let root: URL
    let descriptor: Int32

    init() throws {
        // /tmp is itself a symlink on macOS; the probe starts from this held real directory.
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        #expect(descriptor >= 0)
    }

    deinit {
        close(descriptor)
        try? FileManager.default.removeItem(at: root)
    }

    func directory(_ path: String) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    func file(_ path: String, mode: mode_t = 0o755) throws {
        try directory((path as NSString).deletingLastPathComponent)
        try Data("fixture only; never executed".utf8).write(to: root.appendingPathComponent(path))
        #expect(chmod(root.appendingPathComponent(path).path, mode) == 0)
    }

    func link(_ path: String, _ target: String) throws {
        try directory((path as NSString).deletingLastPathComponent)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(path).path, withDestinationPath: target)
    }

    func native() throws {
        try file("opt/homebrew/bin/brew")
        try directory("opt/homebrew/Library/Homebrew")
    }

    func intel(_ target: String = "../Homebrew/bin/brew") throws {
        try file("usr/local/Homebrew/bin/brew")
        try directory("usr/local/Homebrew/Library/Homebrew")
        try link("usr/local/bin/brew", target)
    }

    func collect() -> HomebrewPrefixTopologyProbe.Observation {
        HomebrewPrefixTopologyProbe.collect(rootDescriptor: descriptor)
    }

    func collect(_ beforeRecheck: () throws -> Void) rethrows -> HomebrewPrefixTopologyProbe.Observation {
        try HomebrewPrefixTopologyProbe.collect(rootDescriptor: descriptor, beforeRecheck: beforeRecheck)
    }
}

@Test("prefix topology requires real markers and accepts exactly the two Intel entry spellings")
func prefixTopologyApprovedMarkers() throws {
    let fixture = try PrefixFixture()
    #expect(fixture.collect() == .init(optHomebrew: .absent, usrLocal: .absent))
    try fixture.directory("usr/local")
    try fixture.native()
    #expect(fixture.collect() == .init(optHomebrew: .present, usrLocal: .absent))
    try fixture.intel()
    #expect(fixture.collect() == .init(optHomebrew: .present, usrLocal: .present))
    try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("usr/local/bin/brew"))
    try fixture.link("usr/local/bin/brew", "/usr/local/Homebrew/bin/brew")
    #expect(fixture.collect().usrLocal == .present)
}

@Test("missing and wrong nonsymlink markers are absent, links are undetermined")
func prefixTopologyMarkerFailures() throws {
    let fixture = try PrefixFixture()
    try fixture.native()
    let marker = fixture.root.appendingPathComponent("opt/homebrew/Library/Homebrew")
    try FileManager.default.removeItem(at: marker)
    #expect(fixture.collect().optHomebrew == .absent)
    try fixture.file("opt/homebrew/Library/Homebrew")
    #expect(fixture.collect().optHomebrew == .absent)
    try FileManager.default.removeItem(at: marker)
    try fixture.link("opt/homebrew/Library/Homebrew", "missing")
    #expect(fixture.collect().optHomebrew == .undetermined)
    try FileManager.default.removeItem(at: marker)
    try fixture.directory("opt/homebrew/Library/Homebrew")
    #expect(chmod(fixture.root.appendingPathComponent("opt/homebrew/bin/brew").path, 0o644) == 0)
    #expect(fixture.collect().optHomebrew == .absent)
}

@Test("an executable truncated during installation cannot establish either prefix")
func prefixTopologyEmptyExecutable() throws {
    let fixture = try PrefixFixture()
    try fixture.native()
    try fixture.intel()
    let native = fixture.root.appendingPathComponent("opt/homebrew/bin/brew")
    let intel = fixture.root.appendingPathComponent("usr/local/Homebrew/bin/brew")
    for file in [native, intel] {
        #expect(truncate(file.path, 0) == 0)
        #expect(access(file.path, X_OK) == 0)
        let observation = fixture.collect()
        #expect(observation.optHomebrew == .undetermined)
        #expect(observation.usrLocal == (file == intel ? .undetermined : .present))
    }
}

@Test("unexpected and dangling Intel links cannot establish installation")
func prefixTopologyIntelLinks() throws {
    for target in ["../../../../opt/homebrew/bin/brew", "missing", "../Homebrew/bin/./brew"] {
        let fixture = try PrefixFixture()
        try fixture.native()
        try fixture.intel(target)
        #expect(fixture.collect().usrLocal == .undetermined)
    }
    let fixture = try PrefixFixture()
    try fixture.intel()
    let executable = fixture.root.appendingPathComponent("usr/local/Homebrew/bin/brew")
    #expect(chmod(executable.path, 0o644) == 0)
    #expect(fixture.collect().usrLocal == .absent)
    try FileManager.default.removeItem(at: executable)
    try fixture.directory("usr/local/Homebrew/bin/brew")
    #expect(fixture.collect().usrLocal == .absent)
    try FileManager.default.removeItem(at: executable)
    #expect(fixture.collect().usrLocal == .undetermined)
}

@Test("symlinked ancestors and executable markers are undetermined")
func prefixTopologyAncestorLinks() throws {
    for path in ["opt", "opt/homebrew", "opt/homebrew/bin", "opt/homebrew/bin/brew", "opt/homebrew/Library"] {
        let fixture = try PrefixFixture()
        try fixture.native()
        let original = fixture.root.appendingPathComponent(path)
        let moved = fixture.root.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: original, to: moved)
        try fixture.link(path, moved.path)
        #expect(fixture.collect().optHomebrew == .undetermined)
    }
}

@Test("shared executable identity is never a positive dual pair")
func prefixTopologySharedIdentity() throws {
    let fixture = try PrefixFixture()
    try fixture.native()
    try fixture.intel()
    let intel = fixture.root.appendingPathComponent("usr/local/Homebrew/bin/brew")
    try FileManager.default.removeItem(at: intel)
    #expect(link(fixture.root.appendingPathComponent("opt/homebrew/bin/brew").path, intel.path) == 0)
    #expect(fixture.collect() == .init(optHomebrew: .undetermined, usrLocal: .undetermined))
}

@Test("topology replacement, including a formerly missing path, invalidates that observation")
func prefixTopologyReplacement() throws {
    let fixture = try PrefixFixture()
    try fixture.native()
    let observation = try fixture.collect {
        try FileManager.default.moveItem(at: fixture.root.appendingPathComponent("opt/homebrew"), to: fixture.root.appendingPathComponent("old"))
        try fixture.native()
        try fixture.intel()
    }
    #expect(observation == .init(optHomebrew: .undetermined, usrLocal: .undetermined))
    enum CallbackFailure: Error { case injected }
    #expect(throws: CallbackFailure.self) {
        try fixture.collect { throw CallbackFailure.injected }
    }
}

@Test("real directory access denial remains undetermined")
func prefixTopologyDenied() throws {
    #expect(geteuid() != 0, "fixture must run non-root to prove denial")
    let fixture = try PrefixFixture()
    try fixture.native()
    let path = fixture.root.appendingPathComponent("opt/homebrew").path
    #expect(chmod(path, 0) == 0)
    defer { chmod(path, 0o755) }
    #expect(fixture.collect().optHomebrew == .undetermined)
}

@Test("each collection sees a later install, a move out of the prefix and a new Intel install")
func prefixTopologyAcrossInstalls() throws {
    let fixture = try PrefixFixture()
    #expect(fixture.collect() == .init(optHomebrew: .absent, usrLocal: .absent))
    try fixture.native()
    #expect(fixture.collect().optHomebrew == .present)
    try FileManager.default.moveItem(
        at: fixture.root.appendingPathComponent("opt/homebrew"),
        to: fixture.root.appendingPathComponent("elsewhere")
    )
    #expect(fixture.collect() == .init(optHomebrew: .absent, usrLocal: .absent))
    try fixture.intel()
    #expect(fixture.collect() == .init(optHomebrew: .absent, usrLocal: .present))
}
