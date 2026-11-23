import CryptoKit
import Foundation

private enum ManifestGenerationError: Error {
    case failed
    /// Carries a reason for the one rejection an operator can act on: a
    /// compatibility window that would be signed into bytes it can never match.
    /// Everything else stays deliberately silent -- the other failures involve
    /// key material, and their inputs are not safe to echo.
    case rejected(String)
}

private struct Limits: Decodable {
    let protocolVersion: UInt8
    let uuidBytes: Int
    let unsignedIntegerFrameBytes: Int
    let frameLengthBytes: Int
    let digestBytes: Int
    let signatureBytes: Int
    let publicKeyBytes: Int
    let maximumSafeInteger: UInt64
    let packageIdentifierUtf8Bytes: Int
    let developerTeamIdentifierAsciiBytes: Int
    let releaseVersionUtf8Bytes: Int
    let compatibilityVersionUtf8Bytes: Int
    let trustRootIdAsciiBytes: Int
    let minimumPackageSizeBytes: UInt64
    let maximumPackageSizeBytes: UInt64
    let manifestValiditySeconds: UInt64
    let endpointUpdateManifestSignedFrames: Int
}

private struct TrustRoot: Decodable {
    let id: String
    let eligibility: String
    let publicKey: String
}

private struct TrustRootRole: Decodable {
    // A list carrying at most one root per eligibility, so a test build and a
    // production build each resolve exactly one active root and neither can
    // pick up the other's. Selection is by `activeRoot(_:eligibility:)`; there
    // is deliberately no "the active root" accessor.
    let active: [TrustRoot]
    let overlap: [TrustRoot]
}

/// The one active root for a build variant's eligibility. Exactly one, or the
/// build stops: zero means the lineage does not exist yet, and more than one
/// means the file broke its own invariant and "the active root" is ambiguous.
/// Signing under an ambiguous root is the failure this exists to prevent.
private func activeRoot(_ role: TrustRootRole, eligibility: String) throws -> TrustRoot {
    let matches = role.active.filter { $0.eligibility == eligibility }
    guard matches.count == 1, let root = matches.first else {
        throw ManifestGenerationError.failed
    }
    return root
}

private struct TrustRoots: Decodable {
    struct Official: Decodable {
        let projectRelease: TrustRootRole
        let rollback: TrustRootRole
    }

    let official: Official
}

private struct Provenance: Decodable {
    struct Package: Decodable {
        let identifier: String
        let version: String
        let sha256: String
        let byteSize: UInt64
    }

    let package: Package
}

private struct Compatibility: Encodable {
    let minimumAgentVersion: String
    let maximumAgentVersion: String
    let minimumMacOSVersion: String
    let maximumMacOSVersion: String
}

private struct Manifest: Encodable {
    let schemaId: String
    let protocolVersion: UInt8
    let manifestId: String
    let projectTrustRootId: String
    let packageIdentifier: String
    let developerTeamIdentifier: String
    let releaseVersion: String
    let packageSizeBytes: UInt64
    let packageSha256: String
    let compatibility: Compatibility
    let channel: String
    let rolloutRing: String
    let rollbackFloor: UInt64
    let issuedAt: UInt64
    let expiresAt: UInt64
    var signature: String
}

private func requiredEnvironment(_ name: String) throws -> String {
    guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
        throw ManifestGenerationError.failed
    }
    return value
}

private func read<T: Decodable>(_ type: T.Type, path: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: URL(fileURLWithPath: path)))
}

private func canonicalBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func decodeCanonicalBase64URL(_ value: String, bytes: Int) throws -> Data {
    guard !value.contains("="),
          value.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
    else {
        throw ManifestGenerationError.failed
    }
    var standard = value.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
    guard let decoded = Data(base64Encoded: standard),
          decoded.count == bytes,
          canonicalBase64URL(decoded) == value
    else {
        throw ManifestGenerationError.failed
    }
    return decoded
}

private func valid(_ value: String, pattern: String, maximumBytes: Int) -> Bool {
    value.lengthOfBytes(using: .utf8) <= maximumBytes
        && value.range(of: pattern, options: .regularExpression) != nil
}

private func uuidBytes(_ value: UUID, expectedBytes: Int) throws -> Data {
    var raw = value.uuid
    let data = withUnsafeBytes(of: &raw) { Data($0) }
    guard data.count == expectedBytes else { throw ManifestGenerationError.failed }
    return data
}

private func unsigned(_ value: UInt64, expectedBytes: Int) throws -> Data {
    guard expectedBytes == MemoryLayout<UInt64>.size else {
        throw ManifestGenerationError.failed
    }
    var bigEndian = value.bigEndian
    return Data(bytes: &bigEndian, count: expectedBytes)
}

private func framed(_ parts: [Data], limits: Limits) throws -> Data {
    guard parts.count == limits.endpointUpdateManifestSignedFrames,
          limits.frameLengthBytes == MemoryLayout<UInt16>.size
    else {
        throw ManifestGenerationError.failed
    }
    var output = Data()
    for part in parts {
        guard part.count <= UInt16.max else { throw ManifestGenerationError.failed }
        var length = UInt16(part.count).bigEndian
        output.append(Data(bytes: &length, count: limits.frameLengthBytes))
        output.append(part)
    }
    return output
}

private func signedBytes(_ manifest: Manifest, limits: Limits) throws -> Data {
    guard let manifestID = UUID(uuidString: manifest.manifestId),
          let packageDigest = try? decodeCanonicalBase64URL(
              manifest.packageSha256,
              bytes: limits.digestBytes
          )
    else {
        throw ManifestGenerationError.failed
    }
    return try framed([
        Data("brewmdm.endpoint-update-manifest".utf8),
        Data([limits.protocolVersion]),
        uuidBytes(manifestID, expectedBytes: limits.uuidBytes),
        Data(manifest.projectTrustRootId.utf8),
        Data(manifest.packageIdentifier.utf8),
        Data(manifest.developerTeamIdentifier.utf8),
        Data(manifest.releaseVersion.utf8),
        unsigned(manifest.packageSizeBytes, expectedBytes: limits.unsignedIntegerFrameBytes),
        packageDigest,
        Data(manifest.compatibility.minimumAgentVersion.utf8),
        Data(manifest.compatibility.maximumAgentVersion.utf8),
        Data(manifest.compatibility.minimumMacOSVersion.utf8),
        Data(manifest.compatibility.maximumMacOSVersion.utf8),
        Data(manifest.channel.utf8),
        Data(manifest.rolloutRing.utf8),
        unsigned(manifest.rollbackFloor, expectedBytes: limits.unsignedIntegerFrameBytes),
        unsigned(manifest.issuedAt, expectedBytes: limits.unsignedIntegerFrameBytes),
        unsigned(manifest.expiresAt, expectedBytes: limits.unsignedIntegerFrameBytes),
    ], limits: limits)
}

private func compareUnsigned(_ lhs: Data.SubSequence, _ rhs: Data) -> ComparisonResult {
    for (left, right) in zip(lhs, rhs) {
        if left < right { return .orderedAscending }
        if left > right { return .orderedDescending }
    }
    return .orderedSame
}

private func subtractUnsigned(_ lhs: Data, _ rhs: Data.SubSequence) -> Data {
    var output = [UInt8](repeating: 0, count: lhs.count)
    var borrow = 0
    for index in lhs.indices.reversed() {
        let value = Int(lhs[index]) - Int(rhs[rhs.index(rhs.startIndex, offsetBy: index)]) - borrow
        if value < 0 {
            output[index] = UInt8(value + 256)
            borrow = 1
        } else {
            output[index] = UInt8(value)
            borrow = 0
        }
    }
    return Data(output)
}

private func normalizedLowS(_ signature: Data, expectedBytes: Int) throws -> Data {
    guard signature.count == expectedBytes, signature.count.isMultiple(of: 2) else {
        throw ManifestGenerationError.failed
    }
    let order = try decodeHex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
    let lowSMaximum = try decodeHex("7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8")
    let half = signature.count / 2
    let s = signature.suffix(half)
    guard order.count == half, lowSMaximum.count == half else {
        throw ManifestGenerationError.failed
    }
    if compareUnsigned(s, lowSMaximum) != .orderedDescending { return signature }
    var normalized = signature
    normalized.replaceSubrange(half..<signature.count, with: subtractUnsigned(order, s))
    return normalized
}

private func decodeHex(_ value: String) throws -> Data {
    guard value.count.isMultiple(of: 2) else { throw ManifestGenerationError.failed }
    var output = Data()
    var index = value.startIndex
    while index < value.endIndex {
        let end = value.index(index, offsetBy: 2)
        guard let byte = UInt8(value[index..<end], radix: 16) else {
            throw ManifestGenerationError.failed
        }
        output.append(byte)
        index = end
    }
    return output
}

private func generate() throws {
    let packagePath = try requiredEnvironment("BREWMDM_RELEASE_PACKAGE")
    let provenancePath = try requiredEnvironment("BREWMDM_RELEASE_PROVENANCE")
    let limits = try read(
        Limits.self,
        path: requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_LIMITS")
    )
    let roots = try read(
        TrustRoots.self,
        path: requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_TRUST_ROOTS")
    )
    let privateKeyPath = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY")
    let outputPath = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_MANIFEST_OUTPUT")
    let minimumAgentVersion = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION")
    let maximumAgentVersion = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION")
    let minimumMacOSVersion = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION")
    let maximumMacOSVersion = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION")
    let developerTeamIdentifier = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_DEVELOPER_TEAM_IDENTIFIER")
    let version = try requiredEnvironment("BREWMDM_VERSION")
    let buildVariant = try requiredEnvironment("BREWMDM_BUILD_VARIANT")
    let channel = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_CHANNEL")
    let rolloutRing = try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_ROLLOUT_RING")
    guard let rollbackFloor = UInt64(
        try requiredEnvironment("BREWMDM_ENDPOINT_UPDATE_ROLLBACK_FLOOR")
    ) else {
        throw ManifestGenerationError.failed
    }

    let requiredEligibility: String
    switch buildVariant {
    case "test":
        requiredEligibility = "test-only"
        guard ProcessInfo.processInfo.environment["BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY"] == "1"
        else { throw ManifestGenerationError.failed }
    case "production":
        requiredEligibility = "production"
        guard ProcessInfo.processInfo.environment["BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY"] == nil
            || ProcessInfo.processInfo.environment["BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY"] == ""
        else { throw ManifestGenerationError.failed }
    default:
        throw ManifestGenerationError.failed
    }
    let projectReleaseActive = try activeRoot(
        roots.official.projectRelease,
        eligibility: requiredEligibility
    )
    let rollbackActive = try activeRoot(roots.official.rollback, eligibility: requiredEligibility)
    guard requiredEligibility == "production" || projectReleaseActive.id.contains("staging")
    else {
        throw ManifestGenerationError.failed
    }
    guard projectReleaseActive.id != rollbackActive.id,
          projectReleaseActive.publicKey != rollbackActive.publicKey
    else {
        throw ManifestGenerationError.failed
    }

    let attributes = try FileManager.default.attributesOfItem(atPath: privateKeyPath)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
          let permissions = attributes[.posixPermissions] as? NSNumber,
          permissions.uint16Value & 0o077 == 0
    else {
        throw ManifestGenerationError.failed
    }
    let privateKeyPEM = try String(contentsOfFile: privateKeyPath, encoding: .utf8)
    let privateKey = try P256.Signing.PrivateKey(pemRepresentation: privateKeyPEM)
    let configuredPublicKey = try decodeCanonicalBase64URL(
        projectReleaseActive.publicKey,
        bytes: limits.publicKeyBytes
    )
    guard Data(privateKey.publicKey.x963Representation) == configuredPublicKey else {
        throw ManifestGenerationError.failed
    }

    let provenance = try read(Provenance.self, path: provenancePath)
    let packageData = try Data(contentsOf: URL(fileURLWithPath: packagePath), options: .mappedIfSafe)
    let packageSize = UInt64(packageData.count)
    let packageDigest = Data(SHA256.hash(data: packageData))
    let packageDigestHex = packageDigest.map { String(format: "%02x", $0) }.joined()
    guard packageSize >= limits.minimumPackageSizeBytes,
          packageSize <= limits.maximumPackageSizeBytes,
          provenance.package.byteSize == packageSize,
          provenance.package.sha256 == packageDigestHex,
          provenance.package.identifier ==
            "\(buildVariant == "test" ? "uk.brewmdm" : "app.brewmdm").agent.\(buildVariant)",
          provenance.package.version == "\(version)-\(buildVariant)",
          valid(
              provenance.package.identifier,
              pattern: "^[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+$",
              maximumBytes: limits.packageIdentifierUtf8Bytes
          ),
          valid(
              provenance.package.version,
              pattern: "^[0-9A-Za-z][0-9A-Za-z.+_-]*$",
              maximumBytes: limits.releaseVersionUtf8Bytes
          ),
          valid(
              developerTeamIdentifier,
              pattern: "^[A-Z0-9]{10}$",
              maximumBytes: limits.developerTeamIdentifierAsciiBytes
          ),
          // The exact grammar the agent's comparator parses. The previous
          // pattern admitted `+build` and `_`, which it either ignores or
          // refuses -- either way the window silently matches nothing.
          [minimumAgentVersion, maximumAgentVersion, minimumMacOSVersion, maximumMacOSVersion]
              .allSatisfy({
                  valid(
                      $0,
                      pattern: "^[0-9]+(\\.[0-9]+)*(-[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?$",
                      maximumBytes: limits.compatibilityVersionUtf8Bytes
                  )
              }),
          channel == "stable" || channel == "beta",
          rolloutRing == "canary" || rolloutRing == "early" || rolloutRing == "broad",
          rollbackFloor <= limits.maximumSafeInteger,
          projectReleaseActive.id.lengthOfBytes(using: .ascii)
              <= limits.trustRootIdAsciiBytes,
          limits.signatureBytes.isMultiple(of: 2)
    else {
        throw ManifestGenerationError.failed
    }

    // Every BrewMDM agent version is a semver prerelease (`X.Y.Z-wave.N.<sha>`)
    // and a prerelease sorts BELOW the same release, so a plain `X.Y.Z` floor
    // excludes the whole fleet and the agent rejects the manifest silently on
    // every poll. `Scripts/normalize-endpoint-update-window.sh` rewrites the
    // floor before the build; this is the last gate before the window enters
    // the signed bytes, after which it cannot be corrected without notarising
    // another package. The macOS floor is deliberately exempt: macOS versions
    // are never prereleases, so a plain `27.0` there means what it says.
    guard minimumAgentVersion.contains("-") else {
        throw ManifestGenerationError.rejected(
            """
            minimumAgentVersion \(minimumAgentVersion) has no prerelease component, \
            so it excludes every X.Y.Z-wave.N.<sha> agent. Use \(minimumAgentVersion)-0.
            """
        )
    }

    let issuedAt = UInt64(Date().timeIntervalSince1970.rounded(.down))
    let (expiresAt, overflow) = issuedAt.addingReportingOverflow(limits.manifestValiditySeconds)
    guard !overflow, expiresAt <= limits.maximumSafeInteger else {
        throw ManifestGenerationError.failed
    }
    var manifest = Manifest(
        schemaId: "urn:brewmdm:protocol:endpoint-update-manifest:v1",
        protocolVersion: limits.protocolVersion,
        manifestId: UUID().uuidString.lowercased(),
        projectTrustRootId: projectReleaseActive.id,
        packageIdentifier: provenance.package.identifier,
        developerTeamIdentifier: developerTeamIdentifier,
        releaseVersion: provenance.package.version,
        packageSizeBytes: packageSize,
        packageSha256: canonicalBase64URL(packageDigest),
        compatibility: Compatibility(
            minimumAgentVersion: minimumAgentVersion,
            maximumAgentVersion: maximumAgentVersion,
            minimumMacOSVersion: minimumMacOSVersion,
            maximumMacOSVersion: maximumMacOSVersion
        ),
        channel: channel,
        rolloutRing: rolloutRing,
        rollbackFloor: rollbackFloor,
        issuedAt: issuedAt,
        expiresAt: expiresAt,
        signature: ""
    )
    let authenticatedBytes = try signedBytes(manifest, limits: limits)
    manifest.signature = canonicalBase64URL(
        try normalizedLowS(
            privateKey.signature(for: authenticatedBytes).rawRepresentation,
            expectedBytes: limits.signatureBytes
        )
    )
    guard try privateKey.publicKey.isValidSignature(
        P256.Signing.ECDSASignature(
            rawRepresentation: decodeCanonicalBase64URL(
                manifest.signature,
                bytes: limits.signatureBytes
            )
        ),
        for: authenticatedBytes
    ),
    !FileManager.default.fileExists(atPath: outputPath)
    else {
        throw ManifestGenerationError.failed
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var encoded = try encoder.encode(manifest)
    encoded.append(0x0A)
    try encoded.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
}

do {
    try generate()
} catch {
    var message = "endpoint update manifest generation failed"
    if case let ManifestGenerationError.rejected(reason) = error {
        message += ": \(reason)"
    }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}
