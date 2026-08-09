import BrewMDMProtocol
import Darwin
import Foundation
import Testing
import zlib

@testable import BrewMDMEndpointUpdate

@Suite("endpoint update package assessment")
struct EndpointUpdatePackageAssessmentTests {
    @Test("requires Gatekeeper and both flat-package metadata authorities to match the manifest")
    func requiresIndependentAuthoritiesToAgree() throws {
        let manifest = try endpointUpdateTestVector().manifest
        let package = try TemporaryPackageFile(data: Data("package".utf8))
        let assessor = EndpointUpdatePackageAssessor(
            gatekeeper: FixtureGatekeeperAssessor(
                result: .init(developerTeamIdentifier: manifest.developerTeamIdentifier)
            ),
            metadataReader: FixturePackageMetadataReader(
                result: .init(
                    packageIdentifier: manifest.packageIdentifier,
                    releaseVersion: manifest.releaseVersion
                )
            )
        )

        #expect(
            try assessor.assess(packageFile: package.file, manifest: manifest)
                == EndpointUpdatePackageAssessment(
                    packageIdentifier: manifest.packageIdentifier,
                    developerTeamIdentifier: manifest.developerTeamIdentifier,
                    releaseVersion: manifest.releaseVersion
                )
        )

        for mismatch in AssessmentMismatch.allCases {
            #expect(throws: EndpointUpdatePackageAssessmentError.rejected) {
                try mismatch.assessor(for: manifest).assess(
                    packageFile: package.file,
                    manifest: manifest
                )
            }
        }
    }

    @Test("reads agreeing PackageInfo and Distribution metadata from a bounded xar")
    func readsFlatPackageMetadata() throws {
        let identifier = "uk.brewmdm.agent.test"
        let version = "0.3.13-wave7.97ae42c-test"
        let package = try TemporaryPackageFile(data: makeXARPackage(
            packageInfo: Data("""
                <?xml version="1.0" encoding="utf-8"?>
                <pkg-info identifier="\(identifier)" version="\(version)"/>
                """.utf8),
            distribution: Data("""
                <?xml version="1.0" encoding="utf-8"?>
                <installer-gui-script>
                  <pkg-ref id="\(identifier)"/>
                  <pkg-ref id="\(identifier)" version="\(version)">#Payload.pkg</pkg-ref>
                </installer-gui-script>
                """.utf8)
        ))

        #expect(
            try EndpointUpdateXARMetadataReader().readMetadata(from: package.file)
                == EndpointUpdatePackageMetadata(
                    packageIdentifier: identifier,
                    releaseVersion: version
                )
        )
    }

    @Test("fails closed on symlink metadata, authority disagreement, and an oversized toc")
    func rejectsUnsafeArchives() throws {
        let identifier = "uk.brewmdm.agent.test"
        let version = "0.3.13-test"
        let packageInfo = Data("<pkg-info identifier=\"\(identifier)\" version=\"\(version)\"/>".utf8)
        let distribution = Data("<installer-gui-script><pkg-ref id=\"\(identifier)\" version=\"\(version)\"/></installer-gui-script>".utf8)

        #expect(throws: EndpointUpdatePackageAssessmentError.rejected) {
            let package = try TemporaryPackageFile(data: makeXARPackage(
                    packageInfo: packageInfo,
                    distribution: distribution,
                    packageInfoType: "symlink"
                ))
            _ = try EndpointUpdateXARMetadataReader().readMetadata(from: package.file)
        }
        #expect(throws: EndpointUpdatePackageAssessmentError.rejected) {
            let package = try TemporaryPackageFile(data: makeXARPackage(
                    packageInfo: packageInfo,
                    distribution: Data("<installer-gui-script><pkg-ref id=\"uk.brewmdm.other\" version=\"\(version)\"/></installer-gui-script>".utf8)
                ))
            _ = try EndpointUpdateXARMetadataReader().readMetadata(from: package.file)
        }

        var oversizedHeader = Data("xar!".utf8)
        appendBigEndian(UInt16(28), to: &oversizedHeader)
        appendBigEndian(UInt16(1), to: &oversizedHeader)
        appendBigEndian(UInt64(1), to: &oversizedHeader)
        appendBigEndian(UInt64(EndpointUpdateLimitsV1.outerIngressBytes + 1), to: &oversizedHeader)
        appendBigEndian(UInt32(0), to: &oversizedHeader)
        oversizedHeader.append(0)
        #expect(throws: EndpointUpdatePackageAssessmentError.rejected) {
            let package = try TemporaryPackageFile(data: oversizedHeader)
            _ = try EndpointUpdateXARMetadataReader().readMetadata(from: package.file)
        }
    }

    @Test(
        "assesses an explicitly supplied notarized package through the platform adapter",
        .enabled(
            if: ProcessInfo.processInfo.environment[
                "BREWMDM_SIGNED_PACKAGE_ASSESSMENT_FIXTURE"
            ] != nil
        )
    )
    func assessesExplicitSignedFixture() throws {
        let path = try #require(
            ProcessInfo.processInfo.environment["BREWMDM_SIGNED_PACKAGE_ASSESSMENT_FIXTURE"]
        )
        let packageData = try Data(contentsOf: URL(fileURLWithPath: path))
        let package = try TemporaryPackageFile(data: packageData)
        let manifestData = try Data(contentsOf: URL(fileURLWithPath: path + ".endpoint-update-manifest.json"))
        let manifest = try EndpointUpdateProtocolV1.decodeManifest(manifestData)
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(chown(directory.path, geteuid(), getegid()) == 0)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gatekeeper = DarwinEndpointUpdateGatekeeperAssessor(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let metadataReader = EndpointUpdateXARMetadataReader()
        #expect(
            try gatekeeper.assessInstallerPackage(package.file).developerTeamIdentifier
                == manifest.developerTeamIdentifier
        )
        #expect(try metadataReader.readMetadata(from: package.file).packageIdentifier == manifest.packageIdentifier)
        let assessor = EndpointUpdatePackageAssessor(
            gatekeeper: gatekeeper,
            metadataReader: metadataReader
        )

        #expect(
            try assessor.assess(packageFile: package.file, manifest: manifest)
                == EndpointUpdatePackageAssessment(
                    packageIdentifier: manifest.packageIdentifier,
                    developerTeamIdentifier: manifest.developerTeamIdentifier,
                    releaseVersion: manifest.releaseVersion
                )
        )
    }
}

private enum AssessmentMismatch: CaseIterable {
    case team
    case packageIdentifier
    case version

    func assessor(for manifest: EndpointUpdateManifestV1) -> EndpointUpdatePackageAssessor<
        FixtureGatekeeperAssessor,
        FixturePackageMetadataReader
    > {
        EndpointUpdatePackageAssessor(
            gatekeeper: FixtureGatekeeperAssessor(
                result: .init(
                    developerTeamIdentifier: self == .team
                        ? "ZYXWV98765" : manifest.developerTeamIdentifier
                )
            ),
            metadataReader: FixturePackageMetadataReader(
                result: .init(
                    packageIdentifier: self == .packageIdentifier
                        ? "uk.brewmdm.other" : manifest.packageIdentifier,
                    releaseVersion: self == .version
                        ? "0.0.1" : manifest.releaseVersion
                )
            )
        )
    }
}

private struct FixtureGatekeeperAssessor: EndpointUpdateGatekeeperAssessing {
    let result: EndpointUpdateGatekeeperAssessment

    func assessInstallerPackage(_ packageFile: EndpointUpdatePackageFile) throws -> EndpointUpdateGatekeeperAssessment {
        result
    }
}

private struct FixturePackageMetadataReader: EndpointUpdatePackageMetadataReading {
    let result: EndpointUpdatePackageMetadata

    func readMetadata(from packageFile: EndpointUpdatePackageFile) throws -> EndpointUpdatePackageMetadata {
        result
    }
}

private final class TemporaryPackageFile {
    let file: EndpointUpdatePackageFile

    init(data: Data) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("brewmdm-assessment-\(UUID().uuidString).pkg")
        try data.write(to: url, options: .withoutOverwriting)
        guard chmod(url.path, S_IRUSR | S_IWUSR) == 0 else {
            try? FileManager.default.removeItem(at: url)
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        file = EndpointUpdatePackageFile(url: url, size: UInt64(data.count))
    }

    deinit {
        try? FileManager.default.removeItem(at: file.url)
    }
}

private func makeXARPackage(
    packageInfo: Data,
    distribution: Data,
    packageInfoType: String = "file"
) throws -> Data {
    let compressedPackageInfo = try zlib(packageInfo)
    let compressedDistribution = try zlib(distribution)
    let toc = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <xar><toc>
          <file id="1"><name>Payload.pkg</name><type>directory</type>
            <file id="2"><name>PackageInfo</name><type>\(packageInfoType)</type><data>
              <encoding style="application/x-gzip"/><size>\(packageInfo.count)</size><offset>0</offset><length>\(compressedPackageInfo.count)</length>
            </data></file>
          </file>
          <file id="3"><name>Distribution</name><type>file</type><data>
            <encoding style="application/x-gzip"/><size>\(distribution.count)</size><offset>\(compressedPackageInfo.count)</offset><length>\(compressedDistribution.count)</length>
          </data></file>
        </toc></xar>
        """.utf8)
    let compressedTOC = try zlib(toc)
    var package = Data("xar!".utf8)
    appendBigEndian(UInt16(28), to: &package)
    appendBigEndian(UInt16(1), to: &package)
    appendBigEndian(UInt64(compressedTOC.count), to: &package)
    appendBigEndian(UInt64(toc.count), to: &package)
    appendBigEndian(UInt32(0), to: &package)
    package.append(compressedTOC)
    package.append(compressedPackageInfo)
    package.append(compressedDistribution)
    return package
}

private func zlib(_ data: Data) throws -> Data {
    var output = Data(count: Int(compressBound(uLong(data.count))))
    var written = uLongf(output.count)
    let result = output.withUnsafeMutableBytes { destination in
        data.withUnsafeBytes { source in
            compress2(
                destination.bindMemory(to: UInt8.self).baseAddress!,
                &written,
                source.bindMemory(to: UInt8.self).baseAddress!,
                uLong(source.count),
                Z_BEST_COMPRESSION
            )
        }
    }
    guard result == Z_OK, written > 0 else {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
    output.removeSubrange(Int(written)..<output.count)
    return output
}

private func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
    var encoded = value.bigEndian
    withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
}
