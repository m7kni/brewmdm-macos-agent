import Foundation
import Testing
@testable import BrewMDMMacOSProcess

func packageHomeFactory(
    directory: URL = FileManager.default.temporaryDirectory
) -> @Sendable () throws -> HomebrewPackageExecutionHome {
    { try HomebrewPackageExecutionHome(parentPath: directory.path) }
}

@Test("package runners get a private parent even when the temporary directory is shared")
func packageHomeUnderSharedTemporaryDirectory() throws {
    let files = FileManager.default
    let shared = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: shared, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: shared) }
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shared.path)

    do {
        let makeHome = packageHomeFactory(directory: shared)
        let first = try makeHome()
        let second = try makeHome()
        try first.validateImmediatelyBeforeSpawn()
        try second.validateImmediatelyBeforeSpawn()
        #expect(first.path != second.path)
    }
    #expect(try files.contentsOfDirectory(atPath: shared.path).isEmpty)
    #expect(try files.attributesOfItem(atPath: shared.path)[.posixPermissions] as? Int == 0o755)
}
