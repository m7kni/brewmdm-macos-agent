import BrewMDMProtocol
import CryptoKit
import Foundation

enum HomebrewDependencyPlanOutput {
    static func decode(
        _ data: Data,
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) throws -> HomebrewDependencyPlanV2 {
        guard operation == .install || operation == .upgrade,
              target.kind == .formula,
              let text = String(data: data, encoding: .utf8)
        else {
            throw HomebrewMutationProcessError.invalidDependencyPlan
        }

        var lines = text.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }
        guard !lines.contains(""),
              lines.count < HomebrewInventoryLimits.maximumPackageRecords
        else {
            throw HomebrewMutationProcessError.invalidDependencyPlan
        }

        do {
            let dependencies = lines.map { identity in
                HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: identity.utf8.contains(0x2F)
                        ? identity : "homebrew/core/\(identity)"
                )
            }
            let references = try canonicalizeHomebrewPackageReferencesV1(
                [target] + dependencies
            )
            _ = try buildHomebrewDependencyPlanBytesV2(
                operation: operation,
                target: target,
                references: references
            )
            return HomebrewDependencyPlanV2(
                operation: operation,
                target: target,
                references: references
            )
        } catch {
            throw HomebrewMutationProcessError.invalidDependencyPlan
        }
    }
}

enum HomebrewAuthoritativeStateProjection {
    static func project(
        _ content: HomebrewInventoryContentV2
    ) throws -> HomebrewAuthoritativePackageState {
        try project(content, greedyOutdated: content.outdated)
    }

    static func project(
        _ content: HomebrewInventoryContentV2,
        greedyOutdated: HomebrewInventoryOutdatedProjectionV2
    ) throws -> HomebrewAuthoritativePackageState {
        try HomebrewInventoryConformance.validate(content)

        let formulaEntries = try content.installed.formulae.map { formula in
            HomebrewAuthoritativePackageState.Entry(
                reference: reference(formula.identity),
                contentDigest: try digest(scopedContent(content, formula: formula)),
                isOutdated: content.outdated.formulae.contains {
                    reference($0.identity) == reference(formula.identity)
                },
                isOutdatedGreedy: greedyOutdated.formulae.contains {
                    reference($0.identity) == reference(formula.identity)
                }
            )
        }
        let caskEntries = try content.installed.casks.map { cask in
            HomebrewAuthoritativePackageState.Entry(
                reference: reference(cask.identity),
                contentDigest: try digest(scopedContent(content, cask: cask)),
                isOutdated: content.outdated.casks.contains {
                    reference($0.identity) == reference(cask.identity)
                },
                isOutdatedGreedy: greedyOutdated.casks.contains {
                    reference($0.identity) == reference(cask.identity)
                }
            )
        }
        return try HomebrewAuthoritativePackageState(
            entries: formulaEntries + caskEntries
        )
    }

    private static func scopedContent(
        _ content: HomebrewInventoryContentV2,
        formula: HomebrewInventoryFormulaV1
    ) -> HomebrewInventoryContentV2 {
        HomebrewInventoryContentV2(
            hashRevision: content.hashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: content.installed.hashRevision,
                sourceFormat: content.installed.sourceFormat,
                formulae: [formula],
                casks: []
            ),
            outdated: HomebrewInventoryOutdatedProjectionV2(
                sourceFormat: content.outdated.sourceFormat,
                formulae: content.outdated.formulae.filter {
                    $0.identity == formula.identity
                },
                casks: []
            ),
            catalogueMetadata: content.catalogueMetadata.filter {
                $0.kind == .formula && $0.identity == reference(formula.identity).identity
            }
        )
    }

    private static func scopedContent(
        _ content: HomebrewInventoryContentV2,
        cask: HomebrewInventoryCaskV1
    ) -> HomebrewInventoryContentV2 {
        HomebrewInventoryContentV2(
            hashRevision: content.hashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: content.installed.hashRevision,
                sourceFormat: content.installed.sourceFormat,
                formulae: [],
                casks: [cask]
            ),
            outdated: HomebrewInventoryOutdatedProjectionV2(
                sourceFormat: content.outdated.sourceFormat,
                formulae: [],
                casks: content.outdated.casks.filter {
                    $0.identity == cask.identity
                }
            ),
            catalogueMetadata: content.catalogueMetadata.filter {
                $0.kind == .cask && $0.identity == reference(cask.identity).identity
            }
        )
    }

    private static func reference(
        _ identity: HomebrewInventoryIdentityV1
    ) -> HomebrewPackageReferenceV1 {
        let kind: HomebrewPackageKindV1
        let defaultTap: String
        switch identity.kind {
        case .formula:
            kind = .formula
            defaultTap = "homebrew/core"
        case .cask:
            kind = .cask
            defaultTap = "homebrew/cask"
        }
        return HomebrewPackageReferenceV1(
            kind: kind,
            identity: "\(identity.tap ?? defaultTap)/\(identity.token)"
        )
    }

    private static func digest(_ content: HomebrewInventoryContentV2) throws -> Data {
        var framed = Data("brewmdm.homebrew-authoritative-entry/v2".utf8)
        framed.append(try HomebrewInventoryConformance.canonicalBytes(for: content))
        return Data(SHA256.hash(data: framed))
    }
}

package struct HomebrewInventoryAuthoritativeStateCollector:
    HomebrewAuthoritativeStateCollecting, Sendable
{
    private let collectContent: @Sendable () async throws -> HomebrewInventoryContentV2
    private let collectContents: (@Sendable () async throws -> (
        content: HomebrewInventoryContentV2,
        greedyOutdated: HomebrewInventoryOutdatedProjectionV2
    ))?

    package init(
        collectContent: @escaping @Sendable () async throws -> HomebrewInventoryContentV2
    ) {
        self.collectContent = collectContent
        collectContents = nil
    }

    package init(
        collectContents: @escaping @Sendable () async throws -> (
            content: HomebrewInventoryContentV2,
            greedyOutdated: HomebrewInventoryOutdatedProjectionV2
        )
    ) {
        collectContent = { try await collectContents().content }
        self.collectContents = collectContents
    }

    package func collect() async throws -> HomebrewAuthoritativePackageState {
        let content: HomebrewInventoryContentV2
        let greedyOutdated: HomebrewInventoryOutdatedProjectionV2
        if let collectContents {
            let pair = try await collectContents()
            content = pair.content
            greedyOutdated = pair.greedyOutdated
        } else {
            content = try await collectContent()
            greedyOutdated = content.outdated
        }
        return try HomebrewAuthoritativeStateProjection.project(
            content,
            greedyOutdated: greedyOutdated
        )
    }
}
