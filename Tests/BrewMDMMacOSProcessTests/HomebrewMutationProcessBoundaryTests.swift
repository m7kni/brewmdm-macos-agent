import BrewMDMProtocol
import BrewMDMInventoryCollector
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("Homebrew mutation process boundary")
struct HomebrewMutationProcessBoundaryTests {
    @Test("formula install has one fixed native Homebrew invocation")
    func formulaInstallInvocationIsFixed() throws {
        let specification = try HomebrewProcessSpecification(
            operation: .install,
            target: HomebrewPackageReferenceV1(
                kind: .formula,
                identity: "homebrew/core/git"
            )
        )

        #expect(HomebrewProcessSpecification.executablePath == "/opt/homebrew/bin/brew")
        #expect(specification.arguments == [
            "install", "--formula", "--force-bottle", "homebrew/core/git",
        ])
    }

    @Test("mutation environment disables implicit update cleanup prompts and analytics")
    func mutationEnvironmentSuppressesImplicitBehavior() {
        let environment = HomebrewProcessEnvironment.make(
            accountName: "brewmdm",
            homeDirectory: "/Users/brewmdm",
            temporaryDirectory: "/private/tmp/brewmdm/"
        )

        #expect(environment["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        #expect(environment["HOMEBREW_NO_INSTALL_CLEANUP"] == "1")
        #expect(environment["HOMEBREW_NO_ASK"] == "1")
        #expect(environment["HOMEBREW_NO_ANALYTICS"] == "1")
        #expect(environment["HOMEBREW_NO_ENV_HINTS"] == "1")
        #expect(environment["HOMEBREW_FORCE_BREW_WRAPPER"] == nil)
    }

    @Test(arguments: [
        (
            HomebrewPolicyOperationV1.uninstall,
            HomebrewPackageKindV1.formula,
            ["uninstall", "--formula", "homebrew/core/git"]
        ),
        (
            HomebrewPolicyOperationV1.uninstall,
            HomebrewPackageKindV1.cask,
            ["uninstall", "--cask", "homebrew/cask/firefox"]
        ),
    ])
    func uninstallInvocationsAreFixed(
        operation: HomebrewPolicyOperationV1,
        kind: HomebrewPackageKindV1,
        arguments: [String]
    ) throws {
        let identity = kind == .formula
            ? "homebrew/core/git" : "homebrew/cask/firefox"

        let specification = try HomebrewProcessSpecification(
            operation: operation,
            target: HomebrewPackageReferenceV1(kind: kind, identity: identity)
        )

        #expect(specification.arguments == arguments)
    }

    @Test("formula upgrade has one fixed native Homebrew invocation")
    func formulaUpgradeInvocationIsFixed() throws {
        let specification = try HomebrewProcessSpecification(
            operation: .upgrade,
            target: HomebrewPackageReferenceV1(
                kind: .formula,
                identity: "homebrew/core/git"
            )
        )

        #expect(specification.arguments == [
            "upgrade", "--formula", "--force-bottle", "homebrew/core/git",
        ])
    }

    @Test(arguments: [
        (HomebrewCaskUpgradePolicyV1.skipSelfUpdating, [
            "upgrade", "--cask", "homebrew/cask/firefox",
        ]),
        (HomebrewCaskUpgradePolicyV1.includeSelfUpdating, [
            "upgrade", "--cask", "--greedy", "homebrew/cask/firefox",
        ]),
    ])
    func caskUpgradeUsesOnlyTheExplicitPolicy(
        policy: HomebrewCaskUpgradePolicyV1,
        arguments: [String]
    ) throws {
        let specification = try HomebrewProcessSpecification(
            operation: .upgrade,
            target: HomebrewPackageReferenceV1(
                kind: .cask,
                identity: "homebrew/cask/firefox"
            ),
            caskUpgradePolicy: policy
        )

        #expect(specification.arguments == arguments)
    }

    @Test("cask upgrade without an explicit policy fails before a mutation process is launched")
    func caskUpgradeWithoutPolicyFailsBeforeMutation() async {
        let process = RecordingMutationProcessExecutor()
        let executor = MacOSHomebrewFixedOperationExecutor(processExecutor: process)

        await #expect(throws: HomebrewMutationProcessError.unsupportedOperation) {
            try await executor.execute(
                operation: .upgrade,
                target: HomebrewPackageReferenceV1(
                    kind: .cask,
                    identity: "homebrew/cask/firefox"
                )
            )
        }
        #expect(await process.arguments.isEmpty)
    }

    @Test("invalid target identity is a fixed boundary error")
    func invalidTargetIsFixedError() {
        #expect(throws: HomebrewMutationProcessError.invalidTarget) {
            try HomebrewProcessSpecification(
                operation: .install,
                target: HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "--arbitrary-argument"
                )
            )
        }
    }

    @Test("the production adapter passes only the internally generated operation")
    func fixedExecutorGeneratesProcessSpecification() async throws {
        let process = RecordingMutationProcessExecutor()
        let executor = MacOSHomebrewFixedOperationExecutor(runner: packageRunner(process))

        try await executor.execute(
            operation: .uninstall,
            target: HomebrewPackageReferenceV1(
                kind: .cask,
                identity: "homebrew/cask/firefox"
            )
        )

        #expect(await process.arguments == [
            ["uninstall", "--cask", "homebrew/cask/firefox"],
        ])
    }

    @Test("the production adapter forwards the explicit cask upgrade policy")
    func fixedExecutorForwardsCaskUpgradePolicy() async throws {
        let process = RecordingMutationProcessExecutor()
        let executor = MacOSHomebrewFixedOperationExecutor(runner: packageRunner(process))

        try await executor.execute(
            operation: .upgrade,
            target: HomebrewPackageReferenceV1(
                kind: .cask,
                identity: "homebrew/cask/firefox"
            ),
            caskUpgradePolicy: .includeSelfUpdating
        )

        #expect(await process.arguments == [
            ["upgrade", "--cask", "--greedy", "homebrew/cask/firefox"],
        ])
    }

    @Test("cask install fails before a mutation process is launched")
    func caskInstallFailsBeforeMutation() async {
        let process = RecordingMutationProcessExecutor()
        let executor = MacOSHomebrewFixedOperationExecutor(processExecutor: process)

        await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
            try await executor.execute(
                operation: .install,
                target: HomebrewPackageReferenceV1(
                    kind: .cask,
                    identity: "homebrew/cask/firefox"
                )
            )
        }
        #expect(await process.arguments.isEmpty)
    }

    @Test("install prediction uses one fixed dependency query")
    func installPredictionInvocationIsFixed() throws {
        let specification = try HomebrewProcessSpecification(
            dependencyPlanFor: HomebrewPackageReferenceV1(
                kind: .formula,
                identity: "homebrew/core/git"
            )
        )

        #expect(specification.arguments == [
            "deps", "--full-name", "--formula", "homebrew/core/git",
        ])
    }

    @Test("dependency output becomes a typed canonical install closure")
    func dependencyOutputBecomesCanonicalPlan() throws {
        let target = HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/git"
        )

        let plan = try HomebrewDependencyPlanOutput.decode(
            Data("openssl@3\nhomebrew/core/zlib\n".utf8),
            operation: .install,
            target: target
        )

        #expect(plan == HomebrewDependencyPlanV2(
            operation: .install,
            target: target,
            references: [
                target,
                HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "homebrew/core/openssl@3"
                ),
                HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "homebrew/core/zlib"
                ),
            ]
        ))
    }

    @Test("untyped dependency output cannot authorize a cask install closure")
    func dependencyOutputRejectsCaskInstall() {
        #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
            try HomebrewDependencyPlanOutput.decode(
                Data("homebrew/core/zlib\nhomebrew/cask/java\n".utf8),
                operation: .install,
                target: HomebrewPackageReferenceV1(
                    kind: .cask,
                    identity: "homebrew/cask/firefox"
                )
            )
        }
    }

    @Test("dependency chatter fails closed instead of becoming package authority")
    func dependencyChatterFailsClosed() {
        #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
            try HomebrewDependencyPlanOutput.decode(
                Data("Downloading metadata...\nhomebrew/core/zlib\n".utf8),
                operation: .install,
                target: HomebrewPackageReferenceV1(
                    kind: .formula,
                    identity: "homebrew/core/git"
                )
            )
        }
    }

    @Test("authoritative state uses canonical full identities and content-sensitive digests")
    func authoritativeStateProjectionIsCanonicalAndContentSensitive() throws {
        let original = HomebrewInventoryContentV2(
            hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
                sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
                formulae: [formula(version: "2.45.0")],
                casks: [cask(version: "126.0")]
            ),
            outdated: HomebrewInventoryOutdatedProjectionV2(
                sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
                formulae: [],
                casks: []
            ),
            catalogueMetadata: []
        )
        let changed = HomebrewInventoryContentV2(
            hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
                sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
                formulae: [formula(version: "2.46.0")],
                casks: [cask(version: "126.0")]
            ),
            outdated: HomebrewInventoryOutdatedProjectionV2(
                sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
                formulae: [],
                casks: []
            ),
            catalogueMetadata: []
        )

        let originalState = try HomebrewAuthoritativeStateProjection.project(original)
        let changedState = try HomebrewAuthoritativeStateProjection.project(changed)

        #expect(originalState.entries.map(\.reference) == [
            HomebrewPackageReferenceV1(
                kind: .cask,
                identity: "homebrew/cask/firefox"
            ),
            HomebrewPackageReferenceV1(
                kind: .formula,
                identity: "homebrew/core/git"
            ),
        ])
        #expect(originalState.entries[0].contentDigest == changedState.entries[0].contentDigest)
        #expect(originalState.entries[1].contentDigest != changedState.entries[1].contentDigest)
        #expect(originalState.digest != changedState.digest)
    }

    @Test("authoritative state keeps normal and greedy cask outdated results independent")
    func authoritativeStateProjectsGreedyCaskOutdatedState() throws {
        let latest = cask(token: "latest", version: "1.0", autoUpdates: false)
        let selfUpdating = cask(token: "self-updating", version: "2.0", autoUpdates: true)
        let ordinary = cask(token: "ordinary", version: "3.0", autoUpdates: false, outdated: true)
        let normal = HomebrewInventoryContentV2(
            hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
                sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
                formulae: [],
                casks: [latest, ordinary, selfUpdating]
            ),
            outdated: HomebrewInventoryOutdatedProjectionV2(
                sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
                formulae: [],
                casks: [outdatedCask(ordinary)]
            ),
            catalogueMetadata: []
        )
        let greedyOutdated = HomebrewInventoryOutdatedProjectionV2(
            sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
            formulae: [],
            casks: [outdatedCask(latest), outdatedCask(ordinary), outdatedCask(selfUpdating)]
        )

        let state = try HomebrewAuthoritativeStateProjection.project(
            normal,
            greedyOutdated: greedyOutdated
        )

        let latestEntry = try #require(state.entries.first {
            $0.reference.identity == "homebrew/cask/latest"
        })
        let selfUpdatingEntry = try #require(state.entries.first {
            $0.reference.identity == "homebrew/cask/self-updating"
        })
        let ordinaryEntry = try #require(state.entries.first {
            $0.reference.identity == "homebrew/cask/ordinary"
        })
        #expect(latestEntry.isOutdated == false)
        #expect(latestEntry.isOutdatedGreedy == true)
        #expect(selfUpdatingEntry.isOutdated == false)
        #expect(selfUpdatingEntry.isOutdatedGreedy == true)
        #expect(ordinaryEntry.isOutdated == true)
        #expect(ordinaryEntry.isOutdatedGreedy == true)
    }

    @Test("greedy outdated decoder admits only a bounded independently validated projection")
    func greedyOutdatedDecoderRejectsMalformedUnknownAndDuplicateNames() throws {
        let installed = HomebrewInventoryContentV1(
            hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
            sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
            formulae: [],
            casks: [
                cask(token: "latest", version: "1.0", autoUpdates: false),
                cask(token: "ordinary", version: "1.0", autoUpdates: false),
            ]
        )
        let valid = HomebrewCommandOutput(stdout: Data("""
        {"formulae":[],"casks":[
          {"name":"latest","installed_versions":["1.0"],"current_version":"2.0","pinned":false,"pinned_version":null},
          {"name":"ordinary","installed_versions":["1.0"],"current_version":"2.0","pinned":false,"pinned_version":null}
        ]}
        """.utf8))

        let projected = try HomebrewInventoryCollector.decodeGreedyOutdated(
            valid,
            installed: installed
        )
        #expect(projected.casks.map(\.identity.token) == ["latest", "ordinary"])

        let malformed = HomebrewCommandOutput(stdout: Data("{}".utf8))
        let unknown = HomebrewCommandOutput(stdout: Data("""
        {"formulae":[],"casks":[{"name":"unknown","installed_versions":["1.0"],"current_version":"2.0","pinned":false,"pinned_version":null}]}
        """.utf8))
        let duplicate = HomebrewCommandOutput(stdout: Data("""
        {"formulae":[],"casks":[
          {"name":"latest","installed_versions":["1.0"],"current_version":"2.0","pinned":false,"pinned_version":null},
          {"name":"latest","installed_versions":["1.0"],"current_version":"2.0","pinned":false,"pinned_version":null}
        ]}
        """.utf8))
        #expect(throws: Error.self) {
            try HomebrewInventoryCollector.decodeGreedyOutdated(malformed, installed: installed)
        }
        #expect(throws: Error.self) {
            try HomebrewInventoryCollector.decodeGreedyOutdated(unknown, installed: installed)
        }
        #expect(throws: Error.self) {
            try HomebrewInventoryCollector.decodeGreedyOutdated(duplicate, installed: installed)
        }
    }

    @Test("authoritative package digests include the V2 outdated projection")
    func authoritativeStateDigestIncludesOutdatedProjection() throws {
        let original = inventoryContent(
            formula: formula(version: "2.45.0")
        )
        let changed = inventoryContent(
            formula: formula(version: "2.45.0", outdated: true),
            outdatedFormulae: [HomebrewInventoryOutdatedRecordV2(
                identity: HomebrewInventoryIdentityV1(
                    kind: .formula,
                    tap: nil,
                    token: "git"
                ),
                installedVersions: ["2.45.0"],
                currentVersion: "2.46.0",
                pinned: false,
                pinnedVersion: nil
            )]
        )

        let originalState = try HomebrewAuthoritativeStateProjection.project(original)
        let changedState = try HomebrewAuthoritativeStateProjection.project(changed)

        #expect(originalState.entries[0].contentDigest != changedState.entries[0].contentDigest)
        #expect(originalState.digest != changedState.digest)
    }

    @Test("authoritative package digests include matching local catalogue metadata")
    func authoritativeStateDigestIncludesMatchingCatalogueMetadata() throws {
        let withoutMetadata = inventoryContent(formula: formula(version: "2.45.0"))
        let withMetadata = inventoryContent(
            formula: formula(version: "2.45.0"),
            catalogueMetadata: [
                HomebrewInventoryCatalogueMetadataEntryV2(
                    kind: .formula,
                    identity: "homebrew/core/git",
                    displayName: "Git",
                    description: nil,
                    homepage: nil,
                    availableVersion: "2.45.0",
                    availability: .init(
                        platform: "macos",
                        architecture: "arm64",
                        status: "bottle",
                        bottleTag: "arm64_tahoe"
                    )
                ),
            ]
        )

        let withoutMetadataState = try HomebrewAuthoritativeStateProjection.project(withoutMetadata)
        let withMetadataState = try HomebrewAuthoritativeStateProjection.project(withMetadata)

        #expect(withoutMetadataState.entries[0].contentDigest != withMetadataState.entries[0].contentDigest)
        #expect(withoutMetadataState.digest != withMetadataState.digest)
    }

    @Test(arguments: InvalidV2InventoryMetadata.allCases)
    func authoritativeStateRejectsInvalidV2Metadata(
        _ invalidMetadata: InvalidV2InventoryMetadata
    ) {
        var content = inventoryContent(formula: formula(version: "2.45.0"))
        switch invalidMetadata {
        case .contentHashRevision:
            content.hashRevision = "untrusted"
        case .installedHashRevision:
            content.installed.hashRevision = "untrusted"
        case .installedSourceFormat:
            content.installed.sourceFormat = "untrusted"
        case .outdatedSourceFormat:
            content.outdated.sourceFormat = "untrusted"
        }

        #expect(throws: HomebrewInventoryProtocolError.self) {
            try HomebrewAuthoritativeStateProjection.project(content)
        }
    }

    @Test("production predictor executes only the fixed install dependency query")
    func productionPredictorUsesFixedQuery() async throws {
        let process = RecordingMutationProcessExecutor(
            stdout: Data("homebrew/core/zlib\n".utf8)
        )
        let predictor = MacOSHomebrewDependencyPlanPredictor(runner: packageRunner(process))
        let target = HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/git"
        )

        let plan = try await predictor.predict(operation: .install, target: target)

        #expect(plan.references == [target, HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/zlib"
        )])
        #expect(await process.arguments == [[
            "deps", "--full-name", "--formula", "homebrew/core/git",
        ]])
    }

    @Test("formula upgrade prediction uses the fixed typed dependency query")
    func formulaUpgradePredictionUsesFixedQuery() async throws {
        let process = RecordingMutationProcessExecutor(
            stdout: Data("homebrew/core/zlib\n".utf8)
        )
        let predictor = MacOSHomebrewDependencyPlanPredictor(runner: packageRunner(process))
        let target = HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/git"
        )

        let plan = try await predictor.predict(operation: .upgrade, target: target)

        #expect(plan.operation == .upgrade)
        #expect(plan.references == [target, HomebrewPackageReferenceV1(
            kind: .formula,
            identity: "homebrew/core/zlib"
        )])
        #expect(await process.arguments == [[
            "deps", "--full-name", "--formula", "homebrew/core/git",
        ]])
    }

    @Test("cask install prediction fails before an untyped dependency query")
    func caskInstallPredictionFailsBeforeDependencyQuery() async {
        let process = RecordingMutationProcessExecutor(
            stdout: Data("homebrew/core/zlib\nhomebrew/cask/java\n".utf8)
        )
        let predictor = MacOSHomebrewDependencyPlanPredictor(processExecutor: process)
        let target = HomebrewPackageReferenceV1(
            kind: .cask,
            identity: "homebrew/cask/firefox"
        )

        await #expect(throws: HomebrewMutationProcessError.invalidDependencyPlan) {
            try await predictor.predict(operation: .install, target: target)
        }
        #expect(await process.arguments.isEmpty)
    }

    @Test("cask upgrade prediction is target-only and executes no dependency query")
    func caskUpgradePredictionIsTargetOnly() async throws {
        let process = RecordingMutationProcessExecutor()
        let predictor = MacOSHomebrewDependencyPlanPredictor(processExecutor: process)
        let target = HomebrewPackageReferenceV1(
            kind: .cask,
            identity: "homebrew/cask/firefox"
        )

        let plan = try await predictor.predict(operation: .upgrade, target: target)

        #expect(plan == HomebrewDependencyPlanV2(
            operation: .upgrade,
            target: target,
            references: [target]
        ))
        #expect(await process.arguments.isEmpty)
    }

    @Test("uninstall prediction is target-only and executes no planning process")
    func uninstallPredictionIsTargetOnly() async throws {
        let process = RecordingMutationProcessExecutor()
        let predictor = MacOSHomebrewDependencyPlanPredictor(processExecutor: process)
        let target = HomebrewPackageReferenceV1(
            kind: .cask,
            identity: "homebrew/cask/firefox"
        )

        let plan = try await predictor.predict(operation: .uninstall, target: target)

        #expect(plan == HomebrewDependencyPlanV2(
            operation: .uninstall,
            target: target,
            references: [target]
        ))
        #expect(await process.arguments.isEmpty)
    }

    @Test("authoritative collector projects fresh inventory content on each call")
    func authoritativeCollectorProjectsFreshContent() async throws {
        let content = HomebrewInventoryContentV2(
            hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
                sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
                formulae: [formula(version: "2.45.0")],
                casks: []
            ),
            outdated: HomebrewInventoryOutdatedProjectionV2(
                sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
                formulae: [],
                casks: []
            ),
            catalogueMetadata: []
        )
        let collector = HomebrewInventoryAuthoritativeStateCollector {
            content
        }

        let state = try await collector.collect()

        #expect(state.entries.map(\.reference) == [
            HomebrewPackageReferenceV1(
                kind: .formula,
                identity: "homebrew/core/git"
            ),
        ])
    }

    private func inventoryContent(
        formula: HomebrewInventoryFormulaV1,
        outdatedFormulae: [HomebrewInventoryOutdatedRecordV2] = [],
        catalogueMetadata: [HomebrewInventoryCatalogueMetadataEntryV2] = []
    ) -> HomebrewInventoryContentV2 {
        HomebrewInventoryContentV2(
            hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
                sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
                formulae: [formula],
                casks: []
            ),
            outdated: HomebrewInventoryOutdatedProjectionV2(
                sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
                formulae: outdatedFormulae,
                casks: []
            ),
            catalogueMetadata: catalogueMetadata
        )
    }

    private func formula(
        version: String,
        outdated: Bool = false
    ) -> HomebrewInventoryFormulaV1 {
        HomebrewInventoryFormulaV1(
            identity: HomebrewInventoryIdentityV1(
                kind: .formula,
                tap: nil,
                token: "git"
            ),
            installed: [
                HomebrewInventoryInstalledVersionV1(
                    version: version,
                    installedOnRequest: true
                ),
            ],
            linkedVersion: version,
            kegOnly: false,
            pinned: false,
            outdated: outdated
        )
    }

    private func cask(
        token: String = "firefox",
        version: String,
        autoUpdates: Bool? = true,
        outdated: Bool = false
    ) -> HomebrewInventoryCaskV1 {
        HomebrewInventoryCaskV1(
            identity: HomebrewInventoryIdentityV1(
                kind: .cask,
                tap: nil,
                token: token
            ),
            installedVersion: version,
            pinned: false,
            pinnedVersion: nil,
            autoUpdates: autoUpdates,
            outdated: outdated
        )
    }

    private func outdatedCask(
        _ cask: HomebrewInventoryCaskV1
    ) -> HomebrewInventoryOutdatedRecordV2 {
        HomebrewInventoryOutdatedRecordV2(
            identity: cask.identity,
            installedVersions: [cask.installedVersion],
            currentVersion: "next",
            pinned: false,
            pinnedVersion: nil
        )
    }

    private func packageRunner(
        _ executor: any HomebrewProcessExecuting
    ) -> MacOSHomebrewProcessRunner {
        MacOSHomebrewProcessRunner(
            executor: executor,
            makePackageExecutionHome: {
                try HomebrewPackageExecutionHome(parentPath: NSTemporaryDirectory())
            }
        )
    }
}

enum InvalidV2InventoryMetadata: CaseIterable, Sendable {
    case contentHashRevision
    case installedHashRevision
    case installedSourceFormat
    case outdatedSourceFormat
}

private actor RecordingMutationProcessExecutor: HomebrewProcessExecuting {
    private let stdout: Data
    private(set) var arguments: [[String]] = []

    init(stdout: Data = Data()) {
        self.stdout = stdout
    }

    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) async throws -> Data {
        arguments.append(specification.arguments)
        return stdout
    }

    @Test("mutation specifications carry their own timeout, distinct from the read timeout")
    func mutationTimeoutIsDistinctFromReadTimeout() throws {
        let read = HomebrewProcessSpecification(command: .inventory)
        let formula = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/git")
        let cask = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/firefox")
        let mutations = [
            try HomebrewProcessSpecification(operation: .install, target: formula),
            try HomebrewProcessSpecification(operation: .uninstall, target: formula),
            try HomebrewProcessSpecification(operation: .uninstall, target: cask),
            try HomebrewProcessSpecification(operation: .upgrade, target: formula),
            try HomebrewProcessSpecification(
                operation: .upgrade, target: cask, caskUpgradePolicy: .includeSelfUpdating
            ),
            try HomebrewProcessSpecification(
                tapName: "acme/tools", remote: "https://github.com/acme/homebrew-tools"
            ),
        ]

        #expect(read.timeout == .seconds(120))
        for specification in mutations {
            #expect(specification.timeout == HomebrewProcessSpecification.mutationTimeout)
            #expect(specification.timeout > read.timeout)
            #expect(specification.stdoutLimit == read.stdoutLimit)
            #expect(specification.stderrLimit == read.stderrLimit)
        }
    }
}
