// swift-tools-version: 6.2

import PackageDescription
import Foundation

let protocolRevision = "b9b5e71852eac5a5b0fa29e8ea2bd36944585dd0"
let buildVariant = ProcessInfo.processInfo.environment["BREWMDM_BUILD_VARIANT"] ?? "production"
guard ["test", "production"].contains(buildVariant) else {
    fatalError("BREWMDM_BUILD_VARIANT must be test or production")
}
let variantSwiftSettings: [SwiftSetting] = [
    .define(buildVariant == "test" ? "BREWMDM_BUILD_VARIANT_TEST" : "BREWMDM_BUILD_VARIANT_PRODUCTION"),
]
let variantCSettings: [CSetting] = [
    .define(buildVariant == "test" ? "BREWMDM_BUILD_VARIANT_TEST" : "BREWMDM_BUILD_VARIANT_PRODUCTION"),
]
let productProtocolRevisionSwiftSettings: [SwiftSetting] = [
    .define("BREWMDM_PROTOCOL_REVISION_\(protocolRevision)"),
]
let agentCoreBuildDependency: Target.Dependency =
    .product(name: "BrewMDMBuild", package: "brewmdm-agent-core")
let agentCoreJSONPreflightDependency: Target.Dependency =
    .product(name: "BrewMDMJSONPreflight", package: "brewmdm-agent-core")
let agentCoreInventoryDependency: Target.Dependency =
    .product(name: "BrewMDMInventoryCore", package: "brewmdm-agent-core")
let endpointUpdateDependencies: [Target.Dependency] = [
    .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
] + (buildVariant == "test" ? [
    .product(name: "BrewMDMProtocolTestTrust", package: "brewmdm-protocol"),
] : [])

let package = Package(
    name: "BrewMDMMacOSAgent",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .library(name: "BrewMDMInventoryCollector", targets: ["BrewMDMInventoryCollector"]),
        .library(name: "BrewMDMMacOSProcess", targets: ["BrewMDMMacOSProcess"]),
        .library(name: "BrewMDMDeviceIdentity", targets: ["BrewMDMDeviceIdentity"]),
        .library(name: "BrewMDMReportingTransport", targets: ["BrewMDMReportingTransport"]),
        .library(name: "BrewMDMEnrollmentTransport", targets: ["BrewMDMEnrollmentTransport"]),
        .library(name: "BrewMDMPolicy", targets: ["BrewMDMPolicy"]),
        .library(name: "BrewMDMXPC", targets: ["BrewMDMXPC"]),
        .executable(name: "brewmdmd", targets: ["BrewMDMDaemonExecutable"]),
        .executable(name: "brewmdm-containment", targets: ["BrewMDMContainmentExecutor"]),
        .executable(name: "brewmdm-user-agent", targets: ["BrewMDMUserAgent"]),
        .executable(name: "brewmdm-install-lifecycle", targets: ["BrewMDMInstallLifecycleExecutable"]),
        .executable(name: "brewmdm-command-observer", targets: ["BrewMDMCommandObserver"]),
        .executable(name: "brewmdm-endpoint-apply", targets: ["BrewMDMEndpointApply"]),
        .executable(name: "brewmdm-script-runner", targets: ["BrewMDMScriptRunner"]),
        .executable(name: "brewmdm-root-helper", targets: ["BrewMDMRootHelper"]),
        .executable(name: "brewmdm-cli", targets: ["BrewMDMCLI"]),
        // Standalone Wave 83 development seam. Packaging deliberately does not install this product.
        .executable(name: "brewmdm-conformance-probe", targets: ["BrewMDMConformanceProbe"]),
        .executable(name: "BrewMDM", targets: ["BrewMDMApp"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/m7kni/brewmdm-protocol.git",
            revision: protocolRevision
        ),
        .package(
            url: "https://github.com/m7kni/brewmdm-agent-core.git",
            revision: "v0.1.51"
        ),
    ] as [Package.Dependency],
    targets: [
        // Every product that Packaging/stage-package-root.sh ships depends on this target.
        .target(
            name: "BrewMDMBuildVariantMarker",
            cSettings: variantCSettings
        ),
        .target(name: "BrewMDMLogging", dependencies: [agentCoreBuildDependency]),
        .target(
            name: "BrewMDMDiagnostics",
            dependencies: [
                "BrewMDMLogging",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMInventoryCollector",
            dependencies: [
                agentCoreBuildDependency,
                agentCoreInventoryDependency,
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        // What both script runners share. It holds no Homebrew or daemon code, because the root
        // job links it.
        .target(
            name: "BrewMDMManagedScript",
            dependencies: [
                agentCoreBuildDependency,
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMMacOSProcess",
            dependencies: [
                agentCoreJSONPreflightDependency,
                "BrewMDMInventoryCollector",
                "BrewMDMManagedScript",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMDeviceIdentity",
            dependencies: [
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMEndpointLogStreaming",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMDeviceIdentity",
                "BrewMDMLogging",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMReportingTransport",
            dependencies: [
                agentCoreJSONPreflightDependency,
                "BrewMDMDeviceIdentity",
                "BrewMDMInventoryCollector",
                "BrewMDMManagedScript",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMEnrollmentTransport",
            dependencies: [
                agentCoreBuildDependency,
                agentCoreJSONPreflightDependency,
                "BrewMDMDeviceIdentity",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMPolicy",
            dependencies: [
                .product(name: "BrewMDMDeviceReporting", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(name: "BrewMDMReleaseVersion"),
        .target(
            name: "BrewMDMEndpointUpdate",
            dependencies: ["BrewMDMReleaseVersion"] + endpointUpdateDependencies,
            swiftSettings: variantSwiftSettings
        ),
        .executableTarget(
            name: "BrewMDMEndpointApply",
            dependencies: ["BrewMDMBuildVariantMarker", "BrewMDMEndpointUpdate", "BrewMDMInventoryCollector"]
                + endpointUpdateDependencies,
            swiftSettings: variantSwiftSettings
        ),
        // The only job that runs admin scripts as root. It must not depend on Homebrew, policy or
        // daemon targets.
        .executableTarget(
            name: "BrewMDMScriptRunner",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMBuildVariantMarker",
                "BrewMDMManagedScript",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMServiceLifecycle",
            path: "Sources/BrewMDMServiceLifecycle",
            exclude: ["BrewMDMUserAgentMain.swift"]
        ),
        .target(name: "BrewMDMHomebrewOwnership"),
        .target(
            name: "BrewMDMDaemon",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMEndpointUpdate",
                "BrewMDMEndpointLogStreaming",
                "BrewMDMDiagnostics",
                "BrewMDMLogging",
                "BrewMDMServiceLifecycle",
                "BrewMDMHomebrewOwnership",
                "BrewMDMDeviceIdentity",
                "BrewMDMEnrollmentTransport",
                "BrewMDMInventoryCollector",
                agentCoreInventoryDependency,
                "BrewMDMMacOSProcess",
                "BrewMDMManagedScript",
                "BrewMDMPolicy",
                "BrewMDMReportingTransport",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ],
            path: "Sources/BrewMDMDaemon",
            exclude: [
                "BrewMDMInstallLifecycleMain.swift",
                "main.swift",
            ],
            sources: [
                "BrewMDMDaemonLaunchGate.swift",
                "BrewMDMDaemonStatusService.swift",
                "BrewMDMDaemonCompanionNotices.swift",
                "BrewMDMDaemonDeviceIdentityKeyProvider.swift",
                "BrewMDMDaemonSelfInstallSubmitter.swift",
                "BrewMDMDaemonPolicyConvergence.swift",
                "BrewMDMDaemonEndpointUpdateComposition.swift",
                "BrewMDMDaemonEndpointLogStreamComposition.swift",
                "BrewMDMEndpointLogStatusStore.swift",
                "BrewMDMEndpointUpdatePollDiagnostic.swift",
                "ReaderBindingMachineReceiver.swift",
                "BrewMDMEnrollmentBindingStore.swift",
                "BrewMDMEnrollmentConfiguration.swift",
                "BrewMDMPreauthorisationCustody.swift",
                "BrewMDMEnrollmentCustodian.swift",
                "BrewMDMEnrollmentDependencies.swift",
                "BrewMDMContainmentPolicyRefresh.swift",
                "BrewMDMContainmentPolicyContextSource.swift",
                "BrewMDMInstalledVersionProjection.swift",
                "HomebrewInventoryChangeMonitor.swift",
                "HomebrewInventoryPublicationPublisher.swift",
                "HomebrewRemoteOperationComposition.swift",
                "HomebrewRemoteReportRefusal.swift",
                "BrewMDMInstallLifecycle.swift",
                "BrewMDMInstallLifecycleCommand.swift",
                "BrewMDMInstallStateStore.swift",
                "BrewMDMHomebrewPreparation.swift",
                "BrewCommandObservationReceiver.swift",
                "BrewCommandObservationRuntime.swift",
                "BrewMDMScriptReplayBootstrap.swift",
                "ScriptReplayBootstrapPortAdapter.swift",
                "ScriptPolicyConvergence.swift",
                "ManagedTapTrustConvergence.swift",
            ],
            swiftSettings: variantSwiftSettings
        ),
        .executableTarget(
            name: "BrewMDMDaemonExecutable",
            dependencies: [
				agentCoreBuildDependency,
                "BrewMDMBuildVariantMarker",
                "BrewMDMDaemon",
                "BrewMDMEndpointLogStreaming",
                "BrewMDMLogging",
                "BrewMDMInventoryCollector",
                "BrewMDMMacOSProcess",
                "BrewMDMPolicy",
                "BrewMDMReportingTransport",
            ],
            path: "Sources/BrewMDMDaemon",
            exclude: [
                "BrewMDMDaemonLaunchGate.swift",
                "BrewMDMDaemonStatusService.swift",
                "BrewMDMDaemonDeviceIdentityKeyProvider.swift",
                "BrewMDMDaemonSelfInstallSubmitter.swift",
                "BrewMDMDaemonPolicyConvergence.swift",
                "BrewMDMDaemonEndpointUpdateComposition.swift",
                "BrewMDMDaemonEndpointLogStreamComposition.swift",
                "BrewMDMEndpointLogStatusStore.swift",
                "BrewMDMEndpointUpdatePollDiagnostic.swift",
                "BrewMDMInstallLifecycle.swift",
                "BrewMDMInstallLifecycleCommand.swift",
                "BrewMDMInstallLifecycleMain.swift",
                "BrewMDMInstallStateStore.swift",
                "BrewMDMHomebrewPreparation.swift",
                "BrewMDMEnrollmentBindingStore.swift",
                "BrewMDMEnrollmentConfiguration.swift",
                "BrewMDMPreauthorisationCustody.swift",
                "BrewMDMEnrollmentCustodian.swift",
                "BrewMDMEnrollmentDependencies.swift",
                "BrewMDMContainmentPolicyRefresh.swift",
                "BrewMDMContainmentPolicyContextSource.swift",
                "BrewMDMInstalledVersionProjection.swift",
                "HomebrewInventoryChangeMonitor.swift",
                "HomebrewInventoryPublicationPublisher.swift",
                "HomebrewRemoteOperationComposition.swift",
                "HomebrewRemoteReportRefusal.swift",
                "BrewCommandObservationReceiver.swift",
                "BrewCommandObservationRuntime.swift",
                "BrewMDMDaemonCompanionNotices.swift",
                "BrewMDMScriptReplayBootstrap.swift",
                "ScriptReplayBootstrapPortAdapter.swift",
                "ScriptPolicyConvergence.swift",
                "ManagedTapTrustConvergence.swift",
            ],
            sources: ["main.swift"]
        ),
        .executableTarget(
            name: "BrewMDMInstallLifecycleExecutable",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMBuildVariantMarker",
                "BrewMDMDaemon",
                "BrewMDMServiceLifecycle",
                "BrewMDMHomebrewOwnership",
            ],
            path: "Sources/BrewMDMDaemon",
            exclude: [
                "BrewMDMDaemonLaunchGate.swift",
                "BrewMDMDaemonStatusService.swift",
                "BrewMDMDaemonDeviceIdentityKeyProvider.swift",
                "BrewMDMDaemonSelfInstallSubmitter.swift",
                "BrewMDMDaemonPolicyConvergence.swift",
                "BrewMDMDaemonEndpointUpdateComposition.swift",
                "BrewMDMDaemonEndpointLogStreamComposition.swift",
                "BrewMDMEndpointLogStatusStore.swift",
                "BrewMDMEndpointUpdatePollDiagnostic.swift",
                "BrewMDMInstallLifecycle.swift",
                "BrewMDMInstallLifecycleCommand.swift",
                "BrewMDMInstallStateStore.swift",
                "BrewMDMHomebrewPreparation.swift",
                "BrewMDMEnrollmentBindingStore.swift",
                "BrewMDMEnrollmentConfiguration.swift",
                "BrewMDMPreauthorisationCustody.swift",
                "BrewMDMEnrollmentCustodian.swift",
                "BrewMDMEnrollmentDependencies.swift",
                "BrewMDMContainmentPolicyRefresh.swift",
                "BrewMDMContainmentPolicyContextSource.swift",
                "BrewMDMInstalledVersionProjection.swift",
                "HomebrewInventoryChangeMonitor.swift",
                "HomebrewInventoryPublicationPublisher.swift",
                "HomebrewRemoteOperationComposition.swift",
                "HomebrewRemoteReportRefusal.swift",
                "BrewCommandObservationReceiver.swift",
                "BrewCommandObservationRuntime.swift",
                "BrewMDMDaemonCompanionNotices.swift",
                "BrewMDMScriptReplayBootstrap.swift",
                "ScriptReplayBootstrapPortAdapter.swift",
                "ScriptPolicyConvergence.swift",
                "ManagedTapTrustConvergence.swift",
                "main.swift",
            ],
            sources: ["BrewMDMInstallLifecycleMain.swift"]
        ),
        .executableTarget(
            name: "BrewMDMCommandObserver",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMBuildVariantMarker",
                "BrewMDMReportingTransport",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ],
            path: "Sources/BrewMDMCommandObserver"
        ),
        .executableTarget(
            name: "BrewMDMContainmentExecutor",
            dependencies: [
                "BrewMDMBuildVariantMarker",
                "BrewMDMDaemon",
                "BrewMDMDiagnostics",
                "BrewMDMEndpointLogStreaming",
                "BrewMDMLogging",
                "BrewMDMInventoryCollector",
                "BrewMDMMacOSProcess",
                "BrewMDMPolicy",
                "BrewMDMReportingTransport",
                "BrewMDMXPC",
            ]
        ),
        .executableTarget(
            name: "BrewMDMUserAgent",
            dependencies: ["BrewMDMBuildVariantMarker"],
            path: "Sources/BrewMDMServiceLifecycle",
            exclude: [
                "BrewMDMServiceAccountLifecycle.swift",
                "BrewMDMServiceHomeDirectory.swift",
                "DarwinBrewMDMServiceAccountSystem.swift",
            ],
            sources: ["BrewMDMUserAgentMain.swift"]
        ),
        .target(
            name: "BrewMDMXPC",
            dependencies: [
                agentCoreBuildDependency,
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .executableTarget(
            name: "BrewMDMRootHelper",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMBuildVariantMarker",
                "BrewMDMDiagnostics",
                "BrewMDMLogging",
                "BrewMDMXPC",
            ],
            swiftSettings: variantSwiftSettings
        ),
        // Doctor's login-shell probe launches a process, so it sits outside the
        // CLI sources, which launch none to collect diagnostics.
        .target(name: "BrewMDMShellProbe"),
        .executableTarget(
            name: "BrewMDMCLI",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMBuildVariantMarker",
                "BrewMDMShellProbe",
                "BrewMDMXPC",
            ]
        ),
        // This target is intentionally incomplete and must not be treated as acceptance evidence.
        .executableTarget(
            name: "BrewMDMConformanceProbe",
            dependencies: ["BrewMDMMacOSProcess", "BrewMDMDaemon", "BrewMDMEndpointUpdate"],
            path: "Sources/BrewMDMConformanceProbe"
        ),
        .executableTarget(
            name: "BrewMDMApp",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMBuildVariantMarker",
                "BrewMDMReleaseVersion",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMLoggingTests",
            dependencies: ["BrewMDMLogging"]
        ),
        .testTarget(
            name: "BrewMDMDiagnosticsTests",
            dependencies: ["BrewMDMDiagnostics", "BrewMDMLogging", .product(name: "BrewMDMProtocol", package: "brewmdm-protocol")]
        ),
        .testTarget(
            name: "BrewMDMInventoryCollectorTests",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMInventoryCollector",
                "BrewMDMMacOSProcess",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMMacOSProcessTests",
            dependencies: [
                "BrewMDMDaemon",
                "BrewMDMMacOSProcess",
                "BrewMDMManagedScript",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMDeviceIdentityTests",
            dependencies: [
                "BrewMDMDeviceIdentity",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMEndpointLogStreamingTests",
            dependencies: [
                "BrewMDMEndpointLogStreaming",
                "BrewMDMDeviceIdentity",
                "BrewMDMLogging",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMReportingTransportTests",
            dependencies: [
                "BrewMDMReportingTransport",
                "BrewMDMDeviceIdentity",
                "BrewMDMInventoryCollector",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMEnrollmentTransportTests",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMEnrollmentTransport",
                "BrewMDMDeviceIdentity",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMPolicyTests",
            dependencies: [
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMEndpointUpdateTests",
            dependencies: ["BrewMDMEndpointUpdate"] + endpointUpdateDependencies,
            swiftSettings: variantSwiftSettings
        ),
        .testTarget(
            name: "BrewMDMEndpointApplyTests",
            dependencies: ["BrewMDMEndpointApply", "BrewMDMEndpointUpdate"]
                + endpointUpdateDependencies,
            swiftSettings: variantSwiftSettings
        ),
        .testTarget(
            name: "BrewMDMReportingTransportPublicAPITests",
            dependencies: [
                "BrewMDMReportingTransport",
                "BrewMDMDeviceIdentity",
            ]
        ),
        .testTarget(
            name: "BrewMDMEnrollmentTransportPublicAPITests",
            dependencies: [
                "BrewMDMEnrollmentTransport",
                "BrewMDMDeviceIdentity",
            ]
        ),
        .testTarget(
            name: "BrewMDMDaemonTests",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMDaemon",
                "BrewMDMDaemonExecutable",
                "BrewMDMEndpointLogStreaming",
                "BrewMDMEndpointUpdate",
                "BrewMDMServiceLifecycle",
                "BrewMDMHomebrewOwnership",
                "BrewMDMLogging",
                "BrewMDMDeviceIdentity",
                "BrewMDMEnrollmentTransport",
                "BrewMDMMacOSProcess",
                "BrewMDMManagedScript",
                "BrewMDMPolicy",
                "BrewMDMReportingTransport",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMScriptRunnerTests",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMManagedScript",
                "BrewMDMScriptRunner",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(name: "BrewMDMServiceLifecycleTests", dependencies: ["BrewMDMServiceLifecycle"]),
        .testTarget(name: "BrewMDMHomebrewOwnershipTests", dependencies: ["BrewMDMHomebrewOwnership"]),
        .testTarget(
            name: "BrewMDMXPCTests",
            dependencies: [
                agentCoreBuildDependency,
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMRootHelperTests",
            dependencies: ["BrewMDMLogging", "BrewMDMRootHelper", "BrewMDMXPC"]
        ),
        .testTarget(
            name: "BrewMDMBuildTests",
            dependencies: [agentCoreBuildDependency],
            swiftSettings: productProtocolRevisionSwiftSettings
        ),
        .testTarget(
            name: "BrewMDMCLITests",
            dependencies: [agentCoreBuildDependency, "BrewMDMCLI", "BrewMDMShellProbe", "BrewMDMXPC"]
        ),
        // BrewMDMInventoryCollector is a *test-only* dependency here: the app never links the
        // collector. It is present so BrewMDMFirstRunTests can switch exhaustively over
        // HomebrewCommand and fail to compile if the first-run "four fixed read-only commands"
        // promise stops matching the commands the daemon actually runs.
        .testTarget(
            name: "BrewMDMAppTests",
            dependencies: ["BrewMDMApp", "BrewMDMInventoryCollector", "BrewMDMXPC"]
        ),
    ] as [Target]
)
