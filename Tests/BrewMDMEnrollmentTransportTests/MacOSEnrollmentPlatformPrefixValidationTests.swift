import Darwin
import Foundation
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("macOS enrollment platform-prefix topology")
struct MacOSEnrollmentPlatformPrefixValidationTests {
  @Test("relative and symlinked prefix paths are refused before publication")
  func rejectsRelativeAndSymlinkedPrefixes() throws {
    #expect(throws: EnrollmentTransportError.terminal) {
      _ = try DarwinMacOSHomebrewPrefixTopology(absolutePrefix: "opt/homebrew")
    }

    let fixture = try PrefixTopologyFixture()
    let target = try fixture.makePrefix(named: "target")
    let link = fixture.root.appending(path: "linked-prefix")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

    #expect(throws: EnrollmentTransportError.terminal) {
      _ = try DarwinMacOSHomebrewPrefixTopology(absolutePrefix: link.path)
    }
  }

  @Test("a prefix substituted after validation is refused on immediate recheck")
  func rejectsSubstitutionOnRecheck() throws {
    let fixture = try PrefixTopologyFixture()
    let prefix = try fixture.makePrefix(named: "selected")
    let validation = try DarwinMacOSHomebrewPrefixTopology(absolutePrefix: prefix.path)

    let retired = fixture.root.appending(path: "retired")
    try FileManager.default.moveItem(at: prefix, to: retired)
    _ = try fixture.makePrefix(named: "selected")

    #expect(throws: EnrollmentTransportError.terminal) {
      try validation.recheck()
    }
  }
}

private final class PrefixTopologyFixture {
  let root: URL

  init() throws {
    root = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
      path: "brewmdm-prefix-topology-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  func makePrefix(named name: String) throws -> URL {
    let prefix = root.appending(path: name, directoryHint: .isDirectory)
    let bin = prefix.appending(path: "bin", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let brew = bin.appending(path: "brew")
    #expect(FileManager.default.createFile(atPath: brew.path, contents: Data("brew".utf8)))
    return prefix
  }
}
