import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation

/// Only the stable core formula path has a versioned resolution we can repeat
/// against the same API cache at launch. Cask upgrades can install dependencies
/// missing from the plan. A third-party tap can change its Ruby definition.
struct HomebrewVersionCeiling: Sendable {
    private let plan: HomebrewDependencyPlanV2
    private let maxima: [String: String]
    private let uncheckedFormulae: Set<String>
    let protectedEnvironment: [String: String]
    let revalidatePolicy: @Sendable () async throws -> Void

    init(
        plan: HomebrewDependencyPlanV2, ceilings: [VersionCeilingV1],
        revalidatePolicy: @escaping @Sendable () async throws -> Void
    ) throws {
        self.revalidatePolicy = revalidatePolicy
        guard plan.operation == .install || plan.operation == .upgrade,
              plan.references.contains(plan.target),
              try canonicalizeHomebrewPackageReferencesV1(plan.references) == plan.references,
              plan.references.allSatisfy({ $0.kind == .formula && $0.identity.hasPrefix("homebrew/core/") })
        else { throw HomebrewMutationProcessError.invalidDependencyPlan }
        self.plan = plan
        let planned = Set(plan.references.map(\.identity))
        var maxima = [String: String]()
        var formulae = [String]()
        var casks = [String]()
        for ceiling in ceilings {
            let identity = ceiling.package.identity
            if ceiling.package.kind == .cask {
                casks.append(identity)
            } else if planned.contains(identity) {
                maxima[identity] = ceiling.maximumVersion
            } else {
                formulae.append(identity)
            }
        }
        self.maxima = maxima
        uncheckedFormulae = Set(formulae)
        // Homebrew may otherwise also upgrade installed dependents. Refuse
        // any capped package outside the checked closure in Homebrew itself.
        guard let deny = HomebrewLocalUpdateDenyProjection(prohibitedFormulae: formulae, prohibitedCasks: casks)
        else { throw HomebrewMutationProcessError.invalidDependencyPlan }
        protectedEnvironment = [
            "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1",
            "HOMEBREW_FORBIDDEN_FORMULAE": deny.formulae,
            "HOMEBREW_FORBIDDEN_CASKS": deny.casks,
        ]
    }

    var candidateQuery: HomebrewProcessSpecification {
        get throws { try HomebrewProcessSpecification(dependencyPlanFor: plan.target, stableCandidate: true) }
    }

    /// The ordinary plan may be an installed receipt. Ask for a conservative
    /// superset of the stable closure, including satisfied dependencies. An
    /// off-plan cap has no version evidence, even if no new keg would be poured.
    func validateCandidate(_ data: Data) throws {
        let candidate = try HomebrewDependencyPlanOutput.decode(data, operation: plan.operation, target: plan.target)
        guard candidate.references.allSatisfy({
            $0.identity.hasPrefix("homebrew/core/") && !uncheckedFormulae.contains($0.identity)
        }) else { throw HomebrewMutationProcessError.invalidDependencyPlan }
    }

    var query: HomebrewProcessSpecification {
        HomebrewProcessSpecification(command: .formulaMetadata(plan.references.map(\.identity)))
    }

    func matches(operation: HomebrewPolicyOperationV1, target: HomebrewPackageReferenceV1) -> Bool {
        operation == plan.operation && target == plan.target
    }

    private struct Metadata: Decodable {
        struct Versions: Decodable { let stable: String }
        struct Keg: Decodable { let version: String }
        struct Formula: Decodable {
            let tap: String
            let name: String
            let fullName: String
            let versions: Versions
            let revision: UInt64
            let installed: [Keg]
        }
        let formulae: [Formula]
        let casks: [String]
    }

    func validate(_ data: Data) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let metadata = try decoder.decode(Metadata.self, from: data)
        var missing = Set(plan.references.map(\.identity))
        guard metadata.casks.isEmpty else { throw HomebrewMutationProcessError.invalidDependencyPlan }
        for formula in metadata.formulae {
            let identity = "\(formula.tap)/\(formula.name)"
            guard formula.tap == "homebrew/core", formula.name == formula.fullName,
                  !formula.installed.contains(where: { $0.version.hasPrefix("HEAD") }),
                  missing.remove(identity) != nil else { throw HomebrewMutationProcessError.invalidDependencyPlan }
            guard let maximum = maxima[identity] else { continue }
            // The stable field is upstream text, not a pkg_version. Do not
            // mistake an underscore in it for Homebrew's separate revision.
            let stable = formula.versions.stable
            guard !stable.contains("_") else { throw HomebrewMutationProcessError.invalidDependencyPlan }
            let candidate = formula.revision == 0 ? stable : "\(stable)_\(formula.revision)"
            // A dependency may be satisfied by an already installed keg.
            for version in [candidate] + formula.installed.map(\.version) {
                switch PackageVersionOrderV1.compare(kind: "formula", left: version, right: maximum).relation {
                case .less, .equal: break
                case .greater, .incomparable: throw HomebrewMutationProcessError.invalidDependencyPlan
                }
            }
        }
        guard missing.isEmpty else { throw HomebrewMutationProcessError.invalidDependencyPlan }
    }
}
