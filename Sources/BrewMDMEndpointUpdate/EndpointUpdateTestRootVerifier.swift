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
    Floor: EndpointUpdateRollbackFloorStore,
    Verifier: EndpointUpdateSignatureVerifier
>: Sendable {
    private let store: Store
    private let rollbackFloorStore: Floor
    private let verifier: Verifier
    private let target: EndpointUpdateTarget
    private let now: @Sendable () -> UInt64

    package init(
        store: Store,
        rollbackFloorStore: Floor,
        verifier: Verifier,
        target: EndpointUpdateTarget,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.store = store
        self.rollbackFloorStore = rollbackFloorStore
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
        } else {
            let currentFloor: UInt64?
            do {
                currentFloor = try rollbackFloorStore.current()
            } catch {
                throw EndpointUpdateStagingError.persistence
            }
            guard currentFloor.map({ manifest.rollbackFloor >= $0 }) ?? true else {
                throw EndpointUpdateStagingError.rollbackFloor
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
        } else {
            switch try rollbackFloorStore.advance(to: manifest.rollbackFloor) {
            case .advanced, .unchanged:
                break
            case .rejected:
                throw EndpointUpdateStagingError.rollbackFloor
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

        switch try rollbackFloorStore.advance(to: directive.rollbackFloor) {
        case .advanced, .unchanged:
            return EndpointUpdateRollbackAuthorization(directive: directive)
        case .rejected:
            throw EndpointUpdateStagingError.rollbackFloor
        }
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

    private func verifies(_ manifest: EndpointUpdateManifestV1) -> Bool {
        guard let transport = try? JSONEncoder().encode(manifest) else { return false }
        return verifier.verifyManifestTransport(transport) == manifest
    }

    private func matchesTarget(_ manifest: EndpointUpdateManifestV1) -> Bool {
        manifest.packageIdentifier == target.packageIdentifier
            && manifest.developerTeamIdentifier == target.developerTeamIdentifier
            && Self.version(target.agentVersion, isWithin: manifest.compatibility.minimumAgentVersion...manifest.compatibility.maximumAgentVersion)
            && Self.version(target.macOSVersion, isWithin: manifest.compatibility.minimumMacOSVersion...manifest.compatibility.maximumMacOSVersion)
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
        rollbackFloorStore: Floor,
        target: EndpointUpdateTarget,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.init(
            store: store,
            rollbackFloorStore: rollbackFloorStore,
            verifier: EndpointUpdateTestRootSignatureVerifier(),
            target: target,
            now: now
        )
    }
}
#endif
