import BrewMDMProtocol
#if BREWMDM_BUILD_VARIANT_TEST
import BrewMDMProtocolTestTrust
#endif
import CryptoKit
import Foundation

package enum EndpointUpdateStagingError: Error, Equatable, Sendable {
    case rejected
    case expired
    case rollbackFloor
    case persistence
}

/// Which admission guard refused, for diagnostics only. Never widens what is
/// thrown, never carries manifest, credential or version material -- only the
/// name of the guard.
package enum EndpointUpdateAdmissionRefusal: String, Equatable, Sendable {
    /// The bytes did not decode at all.
    case undecodable
    /// Decoded, but the manifest names a project trust root this build does not
    /// carry -- a variant or lineage mismatch, not a bad signature.
    case trustRootUnknown = "trust-root-unknown"
    /// Decoded, the root is known, and the signature still did not verify.
    case signatureMismatch = "signature-mismatch"
    case expired
    case packageIdentifier = "package-identifier"
    case developerTeam = "developer-team"
    case agentVersion = "agent-version"
    case macOSVersion = "macos-version"
    case rollbackDirective = "rollback-directive"
}

package struct EndpointUpdateTarget: Equatable, Sendable {
    package let packageIdentifier: String
    package let developerTeamIdentifier: String
    package let agentVersion: String
    package let macOSVersion: String

    package init(
        packageIdentifier: String,
        developerTeamIdentifier: String,
        agentVersion: String,
        macOSVersion: String
    ) {
        self.packageIdentifier = packageIdentifier
        self.developerTeamIdentifier = developerTeamIdentifier
        self.agentVersion = agentVersion
        self.macOSVersion = macOSVersion
    }
}

package struct EndpointUpdateStagedPackage: Equatable, Sendable {
    package let manifest: EndpointUpdateManifestV1
    package let packageData: Data

    package init(manifest: EndpointUpdateManifestV1, packageData: Data) {
        self.manifest = manifest
        self.packageData = packageData
    }
}

package struct EndpointUpdateTerminalStagedManifest: Equatable, Sendable {
    package let manifestID: String
    package let releaseVersion: String

    package init(manifestID: String, releaseVersion: String) {
        self.manifestID = manifestID
        self.releaseVersion = releaseVersion
    }
}

package struct EndpointUpdateAdmission: Equatable, Sendable {
    package let manifest: EndpointUpdateManifestV1

    fileprivate init(manifest: EndpointUpdateManifestV1) {
        self.manifest = manifest
    }
}

package struct EndpointUpdateRollbackAuthorization: Equatable, Sendable {
    fileprivate let directive: RollbackDirectiveV1

    fileprivate init(directive: RollbackDirectiveV1) {
        self.directive = directive
    }
}

package protocol EndpointUpdateStagingStore: Sendable {
    func replace(_ staged: EndpointUpdateStagedPackage) throws
    func read() throws -> EndpointUpdateStagedPackage?
    func clear() throws
}

package protocol EndpointUpdateRollbackFloorStore: Sendable {
    func advance(to floor: UInt64) throws -> EndpointUpdateRollbackFloorAcceptance
    func current() throws -> UInt64?
}

package protocol EndpointUpdateSignatureVerifier: Sendable {
    func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1?
    func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1?
}

package enum EndpointUpdateRollbackFloorAcceptance: Equatable, Sendable {
    case advanced
    case unchanged
    case rejected
}

package enum EndpointUpdateProductionRootVerifier {
    package static func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        guard let manifest = try? EndpointUpdateProtocolV1.decodeManifest(data),
              (try? EndpointUpdateProtocolV1.verifyManifest(manifest)) == true
        else {
            return nil
        }

        return manifest
    }

    package static func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        guard let directive = try? EndpointUpdateProtocolV1.decodeRollbackDirective(data),
              (try? EndpointUpdateProtocolV1.verifyRollbackDirective(directive)) == true
        else {
            return nil
        }

        return directive
    }
}

package struct EndpointUpdateProductionRootSignatureVerifier: EndpointUpdateSignatureVerifier {
    package init() {}

    package func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        EndpointUpdateProductionRootVerifier.verifyManifestTransport(data)
    }

    package func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        EndpointUpdateProductionRootVerifier.verifyRollbackDirectiveTransport(data)
    }
}

#if BREWMDM_BUILD_VARIANT_TEST
// This boundary is compiled only into the test build. Production builds do not
// link BrewMDMProtocolTestTrust and physically lack these verifier entry points.
package enum EndpointUpdateTestRootVerifier {
    package static func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        guard let manifest = try? EndpointUpdateProtocolV1.decodeManifest(data),
              (try? EndpointUpdateTestTrustV1.verifyManifestTestVector(manifest)) == true
        else {
            return nil
        }

        return manifest
    }

    package static func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        guard let directive = try? EndpointUpdateProtocolV1.decodeRollbackDirective(data),
              (try? EndpointUpdateTestTrustV1.verifyRollbackDirectiveTestVector(directive)) == true
        else {
            return nil
        }

        return directive
    }
}

package struct EndpointUpdateTestRootSignatureVerifier: EndpointUpdateSignatureVerifier {
    package init() {}

    package func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        EndpointUpdateTestRootVerifier.verifyManifestTransport(data)
    }

    package func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        EndpointUpdateTestRootVerifier.verifyRollbackDirectiveTransport(data)
    }
}
#endif

package struct EndpointUpdateStager<
    Store: EndpointUpdateStagingStore,
    Verifier: EndpointUpdateSignatureVerifier
>: Sendable {
    private let store: Store
    private let verifier: Verifier
    private let target: EndpointUpdateTarget
    private let now: @Sendable () -> UInt64

    package init(
        store: Store,
        verifier: Verifier,
        target: EndpointUpdateTarget,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.store = store
        self.verifier = verifier
        self.target = target
        self.now = now
    }

    package func admit(
        manifestTransport: Data,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) throws -> EndpointUpdateAdmission {
        guard let manifest = verifier.verifyManifestTransport(manifestTransport) else {
            throw EndpointUpdateStagingError.rejected
        }
        guard manifest.expiresAt > now() else {
            throw EndpointUpdateStagingError.expired
        }
        guard matchesTarget(manifest) else {
            throw EndpointUpdateStagingError.rejected
        }
        if let rollbackAuthorization {
            guard rollbackAuthorization.directive.toManifestDigest
                == (try? EndpointUpdateProtocolV1.manifestDigest(manifest))
            else {
                throw EndpointUpdateStagingError.rejected
            }
        }
        return EndpointUpdateAdmission(manifest: manifest)
    }

    package func stage(
        _ admission: EndpointUpdateAdmission,
        packageData: Data,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) throws -> EndpointUpdateStagedPackage {
        let manifest = admission.manifest
        guard manifest.expiresAt > now() else {
            throw EndpointUpdateStagingError.expired
        }
        guard packageData.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes,
              packageData.count == manifest.packageSizeBytes,
              DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(SHA256.hash(data: packageData))) == manifest.packageSha256 else {
            throw EndpointUpdateStagingError.rejected
        }

        if let rollbackAuthorization {
            guard rollbackAuthorization.directive.toManifestDigest == (try? EndpointUpdateProtocolV1.manifestDigest(manifest)) else {
                throw EndpointUpdateStagingError.rejected
            }
        }

        let staged = EndpointUpdateStagedPackage(manifest: manifest, packageData: packageData)
        do {
            try store.replace(staged)
        } catch {
            throw EndpointUpdateStagingError.persistence
        }
        return staged
    }

    package func revalidate(_ admission: EndpointUpdateAdmission) throws {
        guard admission.manifest.expiresAt > now() else {
            throw EndpointUpdateStagingError.expired
        }
    }

    package func stage(
        _ admission: EndpointUpdateAdmission,
        packageFile: EndpointUpdatePackageFile,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) throws -> EndpointUpdateStagedPackage {
        let packageData: Data
        do {
            packageData = try packageFile.mappedData()
        } catch {
            throw EndpointUpdateStagingError.rejected
        }
        return try stage(
            admission,
            packageData: packageData,
            rollbackAuthorization: rollbackAuthorization
        )
    }

    package func stage(manifestTransport: Data, packageData: Data) throws -> EndpointUpdateStagedPackage {
        try stage(try admit(manifestTransport: manifestTransport), packageData: packageData)
    }

    package func verifyRollbackDirective(
        _ transport: Data,
        from manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdateRollbackAuthorization {
        guard verifies(manifest) else {
            throw EndpointUpdateStagingError.rejected
        }
        guard let directive = verifier.verifyRollbackDirectiveTransport(transport) else {
            throw EndpointUpdateStagingError.rejected
        }
        guard directive.expiresAt > now() else {
            throw EndpointUpdateStagingError.expired
        }
        guard directive.fromManifestDigest == (try? EndpointUpdateProtocolV1.manifestDigest(manifest)) else {
            throw EndpointUpdateStagingError.rejected
        }

        return EndpointUpdateRollbackAuthorization(directive: directive)
    }

    package func staged() throws -> EndpointUpdateStagedPackage? {
        let staged: EndpointUpdateStagedPackage?
        do {
            staged = try store.read()
        } catch {
            throw EndpointUpdateStagingError.persistence
        }
        guard let staged else { return nil }
        guard verifies(staged.manifest),
              staged.manifest.expiresAt > now(),
              matchesTarget(staged.manifest),
              staged.packageData.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes,
              staged.packageData.count == staged.manifest.packageSizeBytes,
              DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
                  Data(SHA256.hash(data: staged.packageData))
              ) == staged.manifest.packageSha256
        else {
            throw EndpointUpdateStagingError.rejected
        }
        return staged
    }

    package func stagedForTerminalOutcome() throws -> EndpointUpdateTerminalStagedManifest? {
        let staged: EndpointUpdateStagedPackage?
        do {
            staged = try store.read()
        } catch {
            throw EndpointUpdateStagingError.persistence
        }
        guard let staged else { return nil }
        guard verifies(staged.manifest) else {
            throw EndpointUpdateStagingError.rejected
        }
        guard staged.packageData.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes,
              staged.packageData.count == staged.manifest.packageSizeBytes,
              DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
                  Data(SHA256.hash(data: staged.packageData))
              ) == staged.manifest.packageSha256
        else {
            throw EndpointUpdateStagingError.rejected
        }
        return EndpointUpdateTerminalStagedManifest(
            manifestID: staged.manifest.manifestId,
            releaseVersion: staged.manifest.releaseVersion
        )
    }

    package func clear() throws {
        do {
            try store.clear()
        } catch {
            throw EndpointUpdateStagingError.persistence
        }
    }

    private func verifies(_ manifest: EndpointUpdateManifestV1) -> Bool {
        guard let transport = try? JSONEncoder().encode(manifest) else { return false }
        return verifier.verifyManifestTransport(transport) == manifest
    }

    private func matchesTarget(_ manifest: EndpointUpdateManifestV1) -> Bool {
        targetRefusal(manifest) == nil
    }

    /// The first target guard this manifest fails, or nil if it matches. Split
    /// out of `matchesTarget` so a refusal can name itself: one `rejected` error
    /// covering four distinct mismatches is what made macos-agent#47 impossible
    /// to diagnose from a log line.
    private func targetRefusal(
        _ manifest: EndpointUpdateManifestV1
    ) -> EndpointUpdateAdmissionRefusal? {
        guard manifest.packageIdentifier == target.packageIdentifier else {
            return .packageIdentifier
        }
        guard manifest.developerTeamIdentifier == target.developerTeamIdentifier else {
            return .developerTeam
        }
        guard Self.version(
            target.agentVersion,
            isWithin: manifest.compatibility.minimumAgentVersion...manifest.compatibility.maximumAgentVersion
        ) else {
            return .agentVersion
        }
        guard Self.version(
            target.macOSVersion,
            isWithin: manifest.compatibility.minimumMacOSVersion...manifest.compatibility.maximumMacOSVersion
        ) else {
            return .macOSVersion
        }
        return nil
    }

    /// Classifies why `admit` would refuse, without throwing and without side
    /// effects. Called only on the failure path, purely to turn one opaque
    /// `rejected` into a closed, non-secret reason. Deliberately additive: it
    /// changes no error type, so nothing that matches on `admit`'s errors moves.
    package func admissionRefusal(
        manifestTransport: Data,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) -> EndpointUpdateAdmissionRefusal? {
        guard let manifest = verifier.verifyManifestTransport(manifestTransport) else {
            // Verification failed. Split the three reasons it can fail: one
            // `signature` covering all of them is indistinguishable from the
            // manifest simply not parsing, which is what left macos-agent#47
            // unresolved through three notarised diagnostic builds.
            guard let decoded = try? EndpointUpdateProtocolV1.decodeManifest(manifestTransport) else {
                return .undecodable
            }
            guard EndpointUpdateTrustRootsV1.projectReleaseRoots.contains(where: {
                $0.id == decoded.projectTrustRootId
            }) else {
                return .trustRootUnknown
            }
            return .signatureMismatch
        }
        guard manifest.expiresAt > now() else { return .expired }
        if let refusal = targetRefusal(manifest) { return refusal }
        if let rollbackAuthorization,
           rollbackAuthorization.directive.toManifestDigest
               != (try? EndpointUpdateProtocolV1.manifestDigest(manifest))
        {
            return .rollbackDirective
        }
        return nil
    }

    private static func version(_ candidate: String, isWithin range: ClosedRange<String>) -> Bool {
        guard let parsedCandidate = parseVersion(candidate),
              let parsedMinimum = parseVersion(range.lowerBound),
              let parsedMaximum = parseVersion(range.upperBound)
        else {
            return false
        }
        return compare(parsedMinimum, parsedMaximum) != .orderedDescending
            && compare(parsedCandidate, parsedMinimum) != .orderedAscending
            && compare(parsedCandidate, parsedMaximum) != .orderedDescending
    }

    private struct ParsedVersion {
        let core: [UInt64]
        let prerelease: [VersionIdentifier]?
    }

    private enum VersionIdentifier {
        case numeric(UInt64)
        case text(String)
    }

    private static func parseVersion(_ value: String) -> ParsedVersion? {
        let buildParts = value.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard !buildParts[0].isEmpty,
              buildParts.count == 1 || !buildParts[1].isEmpty
        else {
            return nil
        }
        let releaseParts = buildParts[0].split(
            separator: "-",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        let components = releaseParts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !components.isEmpty else { return nil }
        var core: [UInt64] = []
        core.reserveCapacity(components.count)
        for component in components {
            guard !component.isEmpty,
                  component.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let numeric = UInt64(component)
            else {
                return nil
            }
            core.append(numeric)
        }

        let prerelease: [VersionIdentifier]?
        if releaseParts.count == 1 {
            prerelease = nil
        } else {
            let identifiers = releaseParts[1].split(
                separator: ".",
                omittingEmptySubsequences: false
            )
            guard !identifiers.isEmpty,
                  identifiers.allSatisfy({ identifier in
                      !identifier.isEmpty
                          && identifier.allSatisfy({
                              $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
                          })
                  })
            else {
                return nil
            }
            prerelease = identifiers.map { identifier in
                if identifier.allSatisfy({ $0.isNumber }), let numeric = UInt64(identifier) {
                    return .numeric(numeric)
                }
                return .text(String(identifier))
            }
        }
        return ParsedVersion(core: core, prerelease: prerelease)
    }

    private static func compare(_ lhs: ParsedVersion, _ rhs: ParsedVersion) -> ComparisonResult {
        let sharedCore = min(lhs.core.count, rhs.core.count)
        for index in lhs.core.indices.prefix(sharedCore) {
            if lhs.core[index] < rhs.core[index] { return .orderedAscending }
            if lhs.core[index] > rhs.core[index] { return .orderedDescending }
        }
        if lhs.core.count != rhs.core.count {
            let remainder = lhs.core.count > rhs.core.count
                ? lhs.core.dropFirst(sharedCore) : rhs.core.dropFirst(sharedCore)
            if !remainder.allSatisfy({ $0 == 0 }) {
                return lhs.core.count > rhs.core.count ? .orderedDescending : .orderedAscending
            }
        }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, .some):
            return .orderedDescending
        case (.some, nil):
            return .orderedAscending
        case let (.some(lhsIdentifiers), .some(rhsIdentifiers)):
            let sharedIdentifiers = min(lhsIdentifiers.count, rhsIdentifiers.count)
            for index in lhsIdentifiers.indices.prefix(sharedIdentifiers) {
                let comparison = compare(
                    lhsIdentifiers[index],
                    rhsIdentifiers[index]
                )
                if comparison != .orderedSame { return comparison }
            }
            if lhsIdentifiers.count == rhsIdentifiers.count { return .orderedSame }
            return lhsIdentifiers.count < rhsIdentifiers.count
                ? .orderedAscending : .orderedDescending
        }
    }

    private static func compare(
        _ lhs: VersionIdentifier,
        _ rhs: VersionIdentifier
    ) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (.numeric(lhsValue), .numeric(rhsValue)):
            if lhsValue == rhsValue { return .orderedSame }
            return lhsValue < rhsValue ? .orderedAscending : .orderedDescending
        case (.numeric, .text):
            return .orderedAscending
        case (.text, .numeric):
            return .orderedDescending
        case let (.text(lhsValue), .text(rhsValue)):
            if lhsValue == rhsValue { return .orderedSame }
            return lhsValue < rhsValue ? .orderedAscending : .orderedDescending
        }
    }
}

#if BREWMDM_BUILD_VARIANT_TEST
package extension EndpointUpdateStager where Verifier == EndpointUpdateTestRootSignatureVerifier {
    init(
        store: Store,
        target: EndpointUpdateTarget,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.init(
            store: store,
            verifier: EndpointUpdateTestRootSignatureVerifier(),
            target: target,
            now: now
        )
    }
}
#endif
