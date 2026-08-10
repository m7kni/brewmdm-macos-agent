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

/// Which project-release trust lineage a build verifies against.
package enum EndpointUpdateTrustLineage: String, Equatable, Sendable {
    case testOnly = "test-only"
    case production
}

package protocol EndpointUpdateSignatureVerifier: Sendable {
    /// The lineage this verifier accepts, so the running process can state it
    /// rather than leave it to be inferred. Every proxy for this value -- the
    /// package receipt, the linked modules, `BrewMDMAgentBuild.variant` -- said
    /// `test` while the daemon's verifier was compiled for `production`, and
    /// nothing the agent emitted could report the difference (macos-agent#47).
    var trustLineage: EndpointUpdateTrustLineage { get }
    /// Verifies a manifest that has already been decoded.
    ///
    /// The decoded value is the unit of verification because the signature
    /// covers length-framed field values, not the JSON that carried them.
    /// Taking bytes here forced every caller already holding a manifest to
    /// re-encode it first, which made verification depend on this process's
    /// encoder reproducing the signer's byte for byte -- a property nothing
    /// guarantees, no test observed, and no log could distinguish from a
    /// genuinely bad signature. See macos-agent#47.
    func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool
    func verifyRollbackDirective(_ directive: RollbackDirectiveV1) -> Bool
    /// Whether this build carries a usable project-release root under `id`.
    ///
    /// Separate from verification because the shared trust-root table lists
    /// roots of every eligibility while a verifier accepts exactly one. Without
    /// this, a manifest signed by a lineage the build cannot verify is
    /// indistinguishable in a log from a tampered signature.
    func carriesProjectReleaseRoot(_ id: String) -> Bool
    /// Requirements, not just extension members, so that a conformer can
    /// substitute them and a test can observe whether a caller reached for
    /// bytes when it already held a decoded manifest.
    func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1?
    func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1?
}

package extension EndpointUpdateSignatureVerifier {
    /// Decodes, then verifies. The single place transport bytes become a
    /// manifest; nothing downstream re-encodes to verify again.
    func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        guard let manifest = try? EndpointUpdateProtocolV1.decodeManifest(data),
              verifyManifest(manifest)
        else {
            return nil
        }
        return manifest
    }

    func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        guard let directive = try? EndpointUpdateProtocolV1.decodeRollbackDirective(data),
              verifyRollbackDirective(directive)
        else {
            return nil
        }
        return directive
    }
}

package enum EndpointUpdateRollbackFloorAcceptance: Equatable, Sendable {
    case advanced
    case unchanged
    case rejected
}

package enum EndpointUpdateProductionRootVerifier {
    package static func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool {
        (try? EndpointUpdateProtocolV1.verifyManifest(manifest)) == true
    }

    package static func verifyRollbackDirective(_ directive: RollbackDirectiveV1) -> Bool {
        (try? EndpointUpdateProtocolV1.verifyRollbackDirective(directive)) == true
    }

    package static let trustLineage = EndpointUpdateTrustLineage.production

    package static func carriesProjectReleaseRoot(_ id: String) -> Bool {
        EndpointUpdateTrustRootsV1.projectReleaseRoots.contains {
            $0.id == id && $0.eligibility == trustLineage.rawValue
        }
    }

    package static func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        EndpointUpdateProductionRootSignatureVerifier().verifyManifestTransport(data)
    }

    package static func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        EndpointUpdateProductionRootSignatureVerifier().verifyRollbackDirectiveTransport(data)
    }
}

package struct EndpointUpdateProductionRootSignatureVerifier: EndpointUpdateSignatureVerifier {
    package init() {}

    package var trustLineage: EndpointUpdateTrustLineage {
        EndpointUpdateProductionRootVerifier.trustLineage
    }

    package func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool {
        EndpointUpdateProductionRootVerifier.verifyManifest(manifest)
    }

    package func verifyRollbackDirective(_ directive: RollbackDirectiveV1) -> Bool {
        EndpointUpdateProductionRootVerifier.verifyRollbackDirective(directive)
    }

    package func carriesProjectReleaseRoot(_ id: String) -> Bool {
        EndpointUpdateProductionRootVerifier.carriesProjectReleaseRoot(id)
    }
}

#if BREWMDM_BUILD_VARIANT_TEST
// This boundary is compiled only into the test build. Production builds do not
// link BrewMDMProtocolTestTrust and physically lack these verifier entry points.
package enum EndpointUpdateTestRootVerifier {
    package static func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool {
        (try? EndpointUpdateTestTrustV1.verifyManifestTestVector(manifest)) == true
    }

    package static func verifyRollbackDirective(_ directive: RollbackDirectiveV1) -> Bool {
        (try? EndpointUpdateTestTrustV1.verifyRollbackDirectiveTestVector(directive)) == true
    }

    package static let trustLineage = EndpointUpdateTrustLineage.testOnly

    package static func carriesProjectReleaseRoot(_ id: String) -> Bool {
        EndpointUpdateTrustRootsV1.projectReleaseRoots.contains {
            $0.id == id && $0.eligibility == trustLineage.rawValue
        }
    }

    package static func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        EndpointUpdateTestRootSignatureVerifier().verifyManifestTransport(data)
    }

    package static func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        EndpointUpdateTestRootSignatureVerifier().verifyRollbackDirectiveTransport(data)
    }
}

package struct EndpointUpdateTestRootSignatureVerifier: EndpointUpdateSignatureVerifier {
    package init() {}

    package var trustLineage: EndpointUpdateTrustLineage {
        EndpointUpdateTestRootVerifier.trustLineage
    }

    package func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool {
        EndpointUpdateTestRootVerifier.verifyManifest(manifest)
    }

    package func verifyRollbackDirective(_ directive: RollbackDirectiveV1) -> Bool {
        EndpointUpdateTestRootVerifier.verifyRollbackDirective(directive)
    }

    package func carriesProjectReleaseRoot(_ id: String) -> Bool {
        EndpointUpdateTestRootVerifier.carriesProjectReleaseRoot(id)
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
        guard let manifest = try? EndpointUpdateProtocolV1.decodeManifest(manifestTransport) else {
            throw EndpointUpdateStagingError.rejected
        }
        return try admit(manifest, rollbackAuthorization: rollbackAuthorization)
    }

    /// Admits a manifest that has already been decoded. This is the form the
    /// resolve path uses: the response is decoded once by the protocol and the
    /// decoded value is admitted directly, so nothing re-encodes a signed
    /// document in order to check its signature.
    package func admit(
        _ manifest: EndpointUpdateManifestV1,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) throws -> EndpointUpdateAdmission {
        guard verifier.verifyManifest(manifest) else {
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
        guard let directive = try? EndpointUpdateProtocolV1.decodeRollbackDirective(transport) else {
            throw EndpointUpdateStagingError.rejected
        }
        return try verifyRollbackDirective(directive, from: manifest)
    }

    package func verifyRollbackDirective(
        _ directive: RollbackDirectiveV1,
        from manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdateRollbackAuthorization {
        guard verifies(manifest) else {
            throw EndpointUpdateStagingError.rejected
        }
        guard verifier.verifyRollbackDirective(directive) else {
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
        verifier.verifyManifest(manifest)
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
        // Verification failed. Split the reasons it can fail: one `signature`
        // covering all of them is indistinguishable from the manifest simply
        // not parsing, which is what left macos-agent#47 unresolved through
        // three notarised diagnostic builds.
        guard let manifest = try? EndpointUpdateProtocolV1.decodeManifest(manifestTransport) else {
            return .undecodable
        }
        return admissionRefusal(manifest, rollbackAuthorization: rollbackAuthorization)
    }

    package func admissionRefusal(
        _ manifest: EndpointUpdateManifestV1,
        rollbackAuthorization: EndpointUpdateRollbackAuthorization? = nil
    ) -> EndpointUpdateAdmissionRefusal? {
        guard verifier.verifyManifest(manifest) else {
            // Asked of the verifier, not of the shared trust-root table: the
            // table lists roots of every eligibility, so consulting it directly
            // reported `signature-mismatch` for a manifest whose lineage this
            // build cannot verify at all.
            guard verifier.carriesProjectReleaseRoot(manifest.projectTrustRootId) else {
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
