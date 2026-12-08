import BrewMDMProtocol
import Darwin
import Foundation
import Security
import Synchronization
import zlib

package enum EndpointUpdatePackageAssessmentError: Error, Equatable, Sendable {
    case rejected
    case persistence
}

package struct EndpointUpdateGatekeeperAssessment: Equatable, Sendable {
    package let developerTeamIdentifier: String

    package init(developerTeamIdentifier: String) {
        self.developerTeamIdentifier = developerTeamIdentifier
    }
}

package struct EndpointUpdatePackageMetadata: Equatable, Sendable {
    package let packageIdentifier: String
    package let releaseVersion: String

    package init(packageIdentifier: String, releaseVersion: String) {
        self.packageIdentifier = packageIdentifier
        self.releaseVersion = releaseVersion
    }
}

package struct EndpointUpdatePackageAssessment: Equatable, Sendable {
    package let packageIdentifier: String
    package let developerTeamIdentifier: String
    package let releaseVersion: String

    package init(
        packageIdentifier: String,
        developerTeamIdentifier: String,
        releaseVersion: String
    ) {
        self.packageIdentifier = packageIdentifier
        self.developerTeamIdentifier = developerTeamIdentifier
        self.releaseVersion = releaseVersion
    }
}

package protocol EndpointUpdatePackageAssessing: Sendable {
    func assess(
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment
}

package protocol EndpointUpdateGatekeeperAssessing: Sendable {
    func assessInstallerPackage(_ packageFile: EndpointUpdatePackageFile) throws -> EndpointUpdateGatekeeperAssessment
}

package protocol EndpointUpdatePackageMetadataReading: Sendable {
    func readMetadata(from packageFile: EndpointUpdatePackageFile) throws -> EndpointUpdatePackageMetadata
}

/// Combines two independent authorities. Gatekeeper owns signature and
/// notarisation policy; the bounded xar reader owns flat-package identity.
package struct EndpointUpdatePackageAssessor<
    Gatekeeper: EndpointUpdateGatekeeperAssessing,
    MetadataReader: EndpointUpdatePackageMetadataReading
>: EndpointUpdatePackageAssessing, Sendable {
    private let gatekeeper: Gatekeeper
    private let metadataReader: MetadataReader

    package init(gatekeeper: Gatekeeper, metadataReader: MetadataReader) {
        self.gatekeeper = gatekeeper
        self.metadataReader = metadataReader
    }

    package func assess(
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        let gatekeeperResult: EndpointUpdateGatekeeperAssessment
        let metadata: EndpointUpdatePackageMetadata
        do {
            gatekeeperResult = try gatekeeper.assessInstallerPackage(packageFile)
            metadata = try metadataReader.readMetadata(from: packageFile)
        } catch {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        guard gatekeeperResult.developerTeamIdentifier == manifest.developerTeamIdentifier,
              metadata.packageIdentifier == manifest.packageIdentifier,
              metadata.releaseVersion == manifest.releaseVersion
        else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        return EndpointUpdatePackageAssessment(
            packageIdentifier: metadata.packageIdentifier,
            developerTeamIdentifier: gatekeeperResult.developerTeamIdentifier,
            releaseVersion: metadata.releaseVersion
        )
    }
}

/// Security.framework still exports SecAssessment on current macOS SDKs, but
/// its declaration is absent from the Swift module. These signatures and keys
/// match Apple's published Security source (SecAssessment.h/.cpp).
@_silgen_name("SecAssessmentCreate")
private func BrewMDMSecAssessmentCreate(
    _ path: CFURL,
    _ flags: UInt64,
    _ context: CFDictionary?,
    _ errors: UnsafeMutablePointer<Unmanaged<CFError>?>?
) -> Unmanaged<CFTypeRef>?

@_silgen_name("SecAssessmentCopyResult")
private func BrewMDMSecAssessmentCopyResult(
    _ assessment: CFTypeRef,
    _ flags: UInt64,
    _ errors: UnsafeMutablePointer<Unmanaged<CFError>?>?
) -> Unmanaged<CFDictionary>?

package struct DarwinEndpointUpdateGatekeeperAssessor:
    EndpointUpdateGatekeeperAssessing,
    Sendable
{
    private static let temporaryName = ".endpoint-update-assessment-v1.pkg"
    private static let lockName = ".endpoint-update-assessment-v1.lock"
    private static let processLock = Mutex(())

    // Values are the public SecAssessment flags from Apple's Security source.
    private static let requestOriginFlag: UInt64 = 1 << 0
    private static let noCacheFlag: UInt64 = 1 << 27
    private static let ignoreCacheFlag: UInt64 = 1 << 28
    private static let enforceFlag: UInt64 = 1 << 26

    private let directory: String
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t

    package init() {
        directory = "/private/var/db/brewmdm"
        expectedOwnerID = geteuid()
        expectedGroupID = getegid()
    }

    package init(testDirectory: String, expectedOwnerID: uid_t, expectedGroupID: gid_t) {
        directory = testDirectory
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
    }

    package func assessInstallerPackage(
        _ packageFile: EndpointUpdatePackageFile
    ) throws -> EndpointUpdateGatekeeperAssessment {
        let packageData: Data
        do {
            packageData = try packageFile.mappedData()
        } catch {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        guard packageData.count >= EndpointUpdateLimitsV1.minimumPackageSizeBytes,
              packageData.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes
        else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }

        return try withTemporaryPackage(packageData) { packageURL in
            let flags = Self.requestOriginFlag | Self.enforceFlag
                | Self.ignoreCacheFlag | Self.noCacheFlag
            let context = ["operation": "operation:install"] as CFDictionary
            var assessmentError: Unmanaged<CFError>?
            guard let assessmentReference = BrewMDMSecAssessmentCreate(
                packageURL as CFURL,
                flags,
                context,
                &assessmentError
            ) else {
                _ = assessmentError?.takeRetainedValue()
                throw EndpointUpdatePackageAssessmentError.rejected
            }
            let assessment = assessmentReference.takeRetainedValue()
            assessmentError = nil
            guard let resultReference = BrewMDMSecAssessmentCopyResult(
                assessment,
                0,
                &assessmentError
            ) else {
                _ = assessmentError?.takeRetainedValue()
                throw EndpointUpdatePackageAssessmentError.rejected
            }
            let result = resultReference.takeRetainedValue() as NSDictionary
            guard result["assessment:verdict"] as? Bool == true,
                  let authority = result["assessment:authority"] as? NSDictionary,
                  authority["assessment:authority:source"] as? String
                    == "Notarized Developer ID",
                  let originator = result["assessment:originator"] as? String,
                  let teamIdentifier = Self.developerTeamIdentifier(from: originator)
            else {
                throw EndpointUpdatePackageAssessmentError.rejected
            }
            return EndpointUpdateGatekeeperAssessment(
                developerTeamIdentifier: teamIdentifier
            )
        }
    }

    private static func developerTeamIdentifier(from originator: String) -> String? {
        let prefix = "Developer ID Installer: "
        guard originator.hasPrefix(prefix), originator.hasSuffix(")"),
              let opening = originator.lastIndex(of: "(")
        else {
            return nil
        }
        let teamStart = originator.index(after: opening)
        let teamEnd = originator.index(before: originator.endIndex)
        let team = String(originator[teamStart..<teamEnd])
        guard team.utf8.count == EndpointUpdateLimitsV1.developerTeamIdentifierAsciiBytes,
              team.unicodeScalars.allSatisfy({ scalar in
                  ("A"..."Z").contains(Character(String(scalar)))
                      || ("0"..."9").contains(Character(String(scalar)))
              })
        else {
            return nil
        }
        return team
    }

    private func withTemporaryPackage<Result: Sendable>(
        _ packageData: Data,
        body: @Sendable (URL) throws -> Result
    ) throws -> Result {
        try Self.processLock.withLock { _ in
            try withTemporaryPackageUnlocked(packageData, body: body)
        }
    }

    private func withTemporaryPackageUnlocked<Result: Sendable>(
        _ packageData: Data,
        body: @Sendable (URL) throws -> Result
    ) throws -> Result {

        let directoryDescriptor = open(
            directory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard directoryDescriptor >= 0 else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        defer { _ = close(directoryDescriptor) }
        var directoryStatus = stat()
        guard fstat(directoryDescriptor, &directoryStatus) == 0,
              (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
              directoryStatus.st_uid == expectedOwnerID,
              directoryStatus.st_gid == expectedGroupID
        else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }

        let lockDescriptor = openat(
            directoryDescriptor,
            Self.lockName,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard lockDescriptor >= 0 else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        defer { _ = close(lockDescriptor) }
        guard fchown(lockDescriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0,
              flock(lockDescriptor, LOCK_EX) == 0
        else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        defer { _ = flock(lockDescriptor, LOCK_UN) }

        try removeSafeStaleTemporaryPackage(directoryDescriptor: directoryDescriptor)
        let packageDescriptor = openat(
            directoryDescriptor,
            Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard packageDescriptor >= 0 else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        defer {
            _ = close(packageDescriptor)
            _ = unlinkat(directoryDescriptor, Self.temporaryName, 0)
        }
        guard fchown(packageDescriptor, expectedOwnerID, expectedGroupID) == 0,
              fchmod(packageDescriptor, S_IRUSR | S_IWUSR) == 0
        else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        try writeAll(packageData, to: packageDescriptor)
        guard fsync(packageDescriptor) == 0 else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        var originalStatus = stat()
        guard fstat(packageDescriptor, &originalStatus) == 0,
              safeTemporaryStatus(originalStatus, expectedSize: packageData.count)
        else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }

        let packageURL = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent(Self.temporaryName, isDirectory: false)
        let result = try body(packageURL)
        var finalStatus = stat()
        guard fstatat(
            directoryDescriptor,
            Self.temporaryName,
            &finalStatus,
            AT_SYMLINK_NOFOLLOW
        ) == 0,
            finalStatus.st_dev == originalStatus.st_dev,
            finalStatus.st_ino == originalStatus.st_ino,
            safeTemporaryStatus(finalStatus, expectedSize: packageData.count)
        else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        return result
    }

    private func removeSafeStaleTemporaryPackage(directoryDescriptor: Int32) throws {
        var status = stat()
        guard fstatat(
            directoryDescriptor,
            Self.temporaryName,
            &status,
            AT_SYMLINK_NOFOLLOW
        ) == 0 else {
            if errno == ENOENT { return }
            throw EndpointUpdatePackageAssessmentError.persistence
        }
        guard safeTemporaryStatus(status, expectedSize: nil),
              unlinkat(directoryDescriptor, Self.temporaryName, 0) == 0
        else {
            throw EndpointUpdatePackageAssessmentError.persistence
        }
    }

    private func safeTemporaryStatus(_ status: stat, expectedSize: Int?) -> Bool {
        (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerID
            && status.st_gid == expectedGroupID
            && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            && status.st_nlink == 1
            && (expectedSize == nil || status.st_size > 0)
            && status.st_size <= EndpointUpdateLimitsV1.maximumPackageSizeBytes
            && (expectedSize.map { status.st_size == $0 } ?? true)
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw EndpointUpdatePackageAssessmentError.persistence
            }
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: written),
                    bytes.count - written
                )
                guard count > 0 else {
                    throw EndpointUpdatePackageAssessmentError.persistence
                }
                written += count
            }
        }
    }
}

package struct EndpointUpdateXARMetadataReader: EndpointUpdatePackageMetadataReading {
    package init() {}

    package func readMetadata(from packageFile: EndpointUpdatePackageFile) throws -> EndpointUpdatePackageMetadata {
        do {
            let packageData = try packageFile.mappedData()
            guard packageData.count >= 28,
                  packageData.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes,
                  packageData.prefix(4) == Data("xar!".utf8),
                  try unsigned16(packageData, at: 4) == 28,
                  try unsigned16(packageData, at: 6) == 1
            else {
                throw EndpointUpdatePackageAssessmentError.rejected
            }
            let compressedTOCSize = try boundedInt(try unsigned64(packageData, at: 8))
            let uncompressedTOCSize = try boundedInt(try unsigned64(packageData, at: 16))
            guard compressedTOCSize > 0,
                  compressedTOCSize <= EndpointUpdateLimitsV1.outerIngressBytes,
                  uncompressedTOCSize > 0,
                  uncompressedTOCSize <= EndpointUpdateLimitsV1.outerIngressBytes,
                  compressedTOCSize <= packageData.count - 28
            else {
                throw EndpointUpdatePackageAssessmentError.rejected
            }
            let compressedTOC = Data(packageData[28..<(28 + compressedTOCSize)])
            let toc = try decompress(
                compressedTOC,
                expectedSize: uncompressedTOCSize
            )
            let entries = try XARTableOfContents.parse(toc)
            let heapStart = 28 + compressedTOCSize
            let packageInfo = try readEntry(entries.packageInfo, from: packageData, heapStart: heapStart)
            let distribution = try readEntry(entries.distribution, from: packageData, heapStart: heapStart)
            let packageInfoMetadata = try PackageInfoXML.parse(packageInfo)
            let distributionMetadata = try DistributionXML.parse(distribution)
            guard packageInfoMetadata == distributionMetadata else {
                throw EndpointUpdatePackageAssessmentError.rejected
            }
            return packageInfoMetadata
        } catch let error as EndpointUpdatePackageAssessmentError {
            throw error
        } catch {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
    }

    private func readEntry(
        _ entry: XAREntry,
        from packageData: Data,
        heapStart: Int
    ) throws -> Data {
        guard entry.type == "file",
              entry.size > 0,
              entry.size <= EndpointUpdateLimitsV1.outerIngressBytes,
              entry.length > 0,
              entry.length <= EndpointUpdateLimitsV1.outerIngressBytes,
              entry.offset <= packageData.count,
              entry.length <= packageData.count,
              heapStart <= packageData.count,
              entry.offset <= packageData.count - heapStart,
              entry.length <= packageData.count - heapStart - entry.offset
        else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        let start = heapStart + entry.offset
        let archived = Data(packageData[start..<(start + entry.length)])
        switch entry.encoding {
        case "application/x-gzip":
            return try decompress(archived, expectedSize: entry.size)
        case "application/octet-stream" where entry.length == entry.size:
            return archived
        default:
            throw EndpointUpdatePackageAssessmentError.rejected
        }
    }
}

private struct XAREntry {
    let type: String
    let encoding: String
    let size: Int
    let offset: Int
    let length: Int
}

private struct XARTableOfContents {
    let packageInfo: XAREntry
    let distribution: XAREntry

    static func parse(_ data: Data) throws -> Self {
        try rejectXMLDeclarations(data)
        let delegate = XARTableOfContentsParser()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), delegate.valid,
              delegate.packageInfoEntries.count == 1,
              delegate.distributionEntries.count == 1
        else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        return Self(
            packageInfo: delegate.packageInfoEntries[0],
            distribution: delegate.distributionEntries[0]
        )
    }
}

private final class XARTableOfContentsParser: NSObject, XMLParserDelegate {
    private struct Frame {
        var names: [String] = []
        var type: String?
        var encoding: String?
        var size: String?
        var offset: String?
        var length: String?
    }

    private var frames: [Frame] = []
    private var text = ""
    private var currentElement = ""
    var valid = true
    var packageInfoEntries: [XAREntry] = []
    var distributionEntries: [XAREntry] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentElement = elementName
        text = ""
        if elementName == "file" {
            frames.append(Frame())
        } else if elementName == "encoding", !frames.isEmpty {
            guard let style = attributeDict["style"],
                  frames[frames.count - 1].encoding.map({ $0 == style }) ?? true
            else {
                valid = false
                return
            }
            frames[frames.count - 1].encoding = style
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard text.utf8.count <= EndpointUpdateLimitsV1.outerIngressBytes - string.utf8.count else {
            valid = false
            return
        }
        text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !frames.isEmpty {
            switch elementName {
            case "name":
                frames[frames.count - 1].names.append(value)
            case "type":
                set(value, at: \Frame.type)
            case "size":
                set(value, at: \Frame.size)
            case "offset":
                set(value, at: \Frame.offset)
            case "length":
                set(value, at: \Frame.length)
            case "file":
                finishFrame(frames.removeLast())
            default:
                break
            }
        }
        currentElement = ""
        text = ""
    }

    func parser(
        _ parser: XMLParser,
        resolveExternalEntityName name: String,
        systemID: String?
    ) -> Data? {
        valid = false
        return nil
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        valid = false
    }

    private func set(_ value: String, at keyPath: WritableKeyPath<Frame, String?>) {
        guard frames[frames.count - 1][keyPath: keyPath].map({ $0 == value }) ?? true else {
            valid = false
            return
        }
        frames[frames.count - 1][keyPath: keyPath] = value
    }

    private func finishFrame(_ frame: Frame) {
        guard !frame.names.isEmpty,
              Set(frame.names).count == 1,
              let name = frame.names.first,
              name == "PackageInfo" || name == "Distribution",
              let type = frame.type,
              let encoding = frame.encoding,
              let size = canonicalInt(frame.size),
              let offset = canonicalInt(frame.offset),
              let length = canonicalInt(frame.length)
        else {
            if frame.names.contains("PackageInfo") || frame.names.contains("Distribution") {
                valid = false
            }
            return
        }
        let entry = XAREntry(
            type: type,
            encoding: encoding,
            size: size,
            offset: offset,
            length: length
        )
        if name == "PackageInfo" {
            packageInfoEntries.append(entry)
        } else {
            distributionEntries.append(entry)
        }
    }
}

private enum PackageInfoXML {
    static func parse(_ data: Data) throws -> EndpointUpdatePackageMetadata {
        try rejectXMLDeclarations(data)
        let delegate = PackageInfoXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), delegate.valid, let metadata = delegate.metadata else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        return metadata
    }
}

private final class PackageInfoXMLParser: NSObject, XMLParserDelegate {
    var valid = true
    var metadata: EndpointUpdatePackageMetadata?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard elementName == "pkg-info" else { return }
        guard metadata == nil,
              let identifier = attributeDict["identifier"],
              let version = attributeDict["version"]
        else {
            valid = false
            return
        }
        metadata = EndpointUpdatePackageMetadata(
            packageIdentifier: identifier,
            releaseVersion: version
        )
    }

    func parser(
        _ parser: XMLParser,
        resolveExternalEntityName name: String,
        systemID: String?
    ) -> Data? {
        valid = false
        return nil
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        valid = false
    }
}

private enum DistributionXML {
    static func parse(_ data: Data) throws -> EndpointUpdatePackageMetadata {
        try rejectXMLDeclarations(data)
        let delegate = DistributionXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), delegate.valid, delegate.metadata.count == 1 else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        return delegate.metadata[0]
    }
}

private final class DistributionXMLParser: NSObject, XMLParserDelegate {
    var valid = true
    var metadata: [EndpointUpdatePackageMetadata] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard elementName == "pkg-ref", let version = attributeDict["version"] else { return }
        guard let identifier = attributeDict["id"] else {
            valid = false
            return
        }
        metadata.append(EndpointUpdatePackageMetadata(
            packageIdentifier: identifier,
            releaseVersion: version
        ))
    }

    func parser(
        _ parser: XMLParser,
        resolveExternalEntityName name: String,
        systemID: String?
    ) -> Data? {
        valid = false
        return nil
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        valid = false
    }
}

private func rejectXMLDeclarations(_ data: Data) throws {
    guard data.range(of: Data("<!DOCTYPE".utf8)) == nil,
          data.range(of: Data("<!ENTITY".utf8)) == nil
    else {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
}

private func canonicalInt(_ value: String?) -> Int? {
    guard let value, !value.isEmpty,
          value.allSatisfy({ $0.isASCII && $0.isNumber }),
          let parsed = Int(value), String(parsed) == value
    else {
        return nil
    }
    return parsed
}

private func unsigned16(_ data: Data, at offset: Int) throws -> UInt16 {
    guard offset >= 0, offset <= data.count - MemoryLayout<UInt16>.size else {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
    return data[offset..<(offset + 2)].reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
}

private func unsigned64(_ data: Data, at offset: Int) throws -> UInt64 {
    guard offset >= 0, offset <= data.count - MemoryLayout<UInt64>.size else {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
    return data[offset..<(offset + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
}

private func boundedInt(_ value: UInt64) throws -> Int {
    guard value <= UInt64(Int.max) else {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
    return Int(value)
}

private func decompress(_ data: Data, expectedSize: Int) throws -> Data {
    guard expectedSize > 0, expectedSize <= EndpointUpdateLimitsV1.outerIngressBytes,
          data.count > 0, data.count <= EndpointUpdateLimitsV1.outerIngressBytes
    else {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
    var output = Data(count: expectedSize + 1)
    var decodedSize = uLongf(output.count)
    let result = output.withUnsafeMutableBytes { destination in
        data.withUnsafeBytes { source in
            uncompress(
                destination.bindMemory(to: UInt8.self).baseAddress!,
                &decodedSize,
                source.bindMemory(to: UInt8.self).baseAddress!,
                uLong(source.count)
            )
        }
    }
    guard result == Z_OK, decodedSize == expectedSize else {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
    output.removeLast()
    return output
}
