// swift-tools-version: 6.1

import PackageDescription
import Foundation

let protocolRevision = "1b8999df67e7f45f3a2b829b042a6509a9a9949d"
let buildVariant = ProcessInfo.processInfo.environment["BREWMDM_BUILD_VARIANT"] ?? "production"
guard ["test", "production"].contains(buildVariant) else {
    fatalError("BREWMDM_BUILD_VARIANT must be test or production")
}
let variantSwiftSettings: [SwiftSetting] = [
    .define(buildVariant == "test" ? "BREWMDM_BUILD_VARIANT_TEST" : "BREWMDM_BUILD_VARIANT_PRODUCTION"),
    .define("BREWMDM_PROTOCOL_REVISION_1b8999df67e7f45f3a2b829b042a6509a9a9949d"),
]
let endpointUpdateDependencies: [Target.Dependency] = [
    .product(name: "BrewMDMProtocol", package: "protocol"),
] + (buildVariant == "test" ? [
    .product(name: "BrewMDMProtocolTestTrust", package: "protocol"),
] : [])

let package = Package(
    name: "BrewMDMMacOSAgent",
    platforms: [
        .macOS("26.0"),
    ],
    products: [
        .library(name: "BrewMDMInventoryCore", targets: ["BrewMDMInventoryCore"]),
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
        .executable(name: "brewmdm-root-helper", targets: ["BrewMDMRootHelper"]),
        .executable(name: "brewmdm-cli", targets: ["BrewMDMCLI"]),
        .executable(name: "BrewMDM", targets: ["BrewMDMApp"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/brewmdm/protocol.git",
            revision: protocolRevision
        ),
    ],
    targets: [
        .target(
            name: "BrewMDMBuild",
            dependencies: [
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ],
            swiftSettings: variantSwiftSettings
        ),
        .target(name: "BrewMDMLogging", dependencies: ["BrewMDMBuild"]),
        .target(
            name: "BrewMDMDiagnostics",
            dependencies: [
                "BrewMDMLogging",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMInventoryCore",
            dependencies: [
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMInventoryCollector",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMInventoryCore",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMMacOSProcess",
            dependencies: [
                "BrewMDMInventoryCollector",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMDeviceIdentity",
            dependencies: [
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMEndpointLogStreaming",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMDeviceIdentity",
                "BrewMDMLogging",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMReportingTransport",
            dependencies: [
                "BrewMDMDeviceIdentity",
                "BrewMDMInventoryCollector",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMEnrollmentTransport",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMDeviceIdentity",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMPolicy",
            dependencies: [
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMEndpointUpdate",
            dependencies: endpointUpdateDependencies,
            swiftSettings: variantSwiftSettings
        ),
        .executableTarget(
            name: "BrewMDMEndpointApply",
            dependencies: ["BrewMDMEndpointUpdate"] + endpointUpdateDependencies,
            swiftSettings: variantSwiftSettings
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
                "BrewMDMBuild",
                "BrewMDMEndpointUpdate",
                "BrewMDMEndpointLogStreaming",
                "BrewMDMDiagnostics",
                "BrewMDMLogging",
                "BrewMDMServiceLifecycle",
                "BrewMDMHomebrewOwnership",
                "BrewMDMDeviceIdentity",
                "BrewMDMEnrollmentTransport",
                "BrewMDMInventoryCollector",
                "BrewMDMInventoryCore",
                "BrewMDMMacOSProcess",
                "BrewMDMPolicy",
                "BrewMDMReportingTransport",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ],
            path: "Sources/BrewMDMDaemon",
            exclude: [
                "BrewMDMInstallLifecycleMain.swift",
                "main.swift",
            ],
            sources: [
                "BrewMDMDaemonLaunchGate.swift",
                "BrewMDMDaemonDeviceIdentityKeyProvider.swift",
                "BrewMDMDaemonSelfInstallSubmitter.swift",
                "BrewMDMDaemonPolicyConvergence.swift",
                "BrewMDMDaemonEndpointUpdateComposition.swift",
                "BrewMDMDaemonEndpointLogStreamComposition.swift",
                "BrewMDMEndpointUpdatePollDiagnostic.swift",
                "BrewMDMEnrollmentBindingStore.swift",
                "BrewMDMEnrollmentConfiguration.swift",
                "BrewMDMEnrollmentCustodian.swift",
                "BrewMDMInstalledVersionProjection.swift",
                "HomebrewInventoryChangeMonitor.swift",
                "HomebrewRemoteOperationComposition.swift",
                "BrewMDMInstallLifecycle.swift",
                "BrewMDMInstallLifecycleCommand.swift",
                "BrewMDMInstallStateStore.swift",
                "BrewCommandObservationReceiver.swift",
                "BrewCommandObservationRuntime.swift",
            ],
            swiftSettings: variantSwiftSettings
        ),
        .executableTarget(
            name: "BrewMDMDaemonExecutable",
            dependencies: [
				"BrewMDMBuild",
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
                "BrewMDMDaemonDeviceIdentityKeyProvider.swift",
                "BrewMDMDaemonSelfInstallSubmitter.swift",
                "BrewMDMDaemonPolicyConvergence.swift",
                "BrewMDMDaemonEndpointUpdateComposition.swift",
                "BrewMDMDaemonEndpointLogStreamComposition.swift",
                "BrewMDMEndpointUpdatePollDiagnostic.swift",
                "BrewMDMInstallLifecycle.swift",
                "BrewMDMInstallLifecycleCommand.swift",
                "BrewMDMInstallLifecycleMain.swift",
                "BrewMDMInstallStateStore.swift",
                "BrewMDMEnrollmentBindingStore.swift",
                "BrewMDMEnrollmentConfiguration.swift",
                "BrewMDMEnrollmentCustodian.swift",
                "BrewMDMInstalledVersionProjection.swift",
                "HomebrewInventoryChangeMonitor.swift",
                "HomebrewRemoteOperationComposition.swift",
                "BrewCommandObservationReceiver.swift",
                "BrewCommandObservationRuntime.swift",
            ],
            sources: ["main.swift"]
        ),
        .executableTarget(
            name: "BrewMDMInstallLifecycleExecutable",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMDaemon",
                "BrewMDMServiceLifecycle",
                "BrewMDMHomebrewOwnership",
            ],
            path: "Sources/BrewMDMDaemon",
            exclude: [
                "BrewMDMDaemonLaunchGate.swift",
                "BrewMDMDaemonDeviceIdentityKeyProvider.swift",
                "BrewMDMDaemonSelfInstallSubmitter.swift",
                "BrewMDMDaemonPolicyConvergence.swift",
                "BrewMDMDaemonEndpointUpdateComposition.swift",
                "BrewMDMDaemonEndpointLogStreamComposition.swift",
                "BrewMDMEndpointUpdatePollDiagnostic.swift",
                "BrewMDMInstallLifecycle.swift",
                "BrewMDMInstallLifecycleCommand.swift",
                "BrewMDMInstallStateStore.swift",
                "BrewMDMEnrollmentBindingStore.swift",
                "BrewMDMEnrollmentConfiguration.swift",
                "BrewMDMEnrollmentCustodian.swift",
                "BrewMDMInstalledVersionProjection.swift",
                "HomebrewInventoryChangeMonitor.swift",
                "HomebrewRemoteOperationComposition.swift",
                "BrewCommandObservationReceiver.swift",
                "BrewCommandObservationRuntime.swift",
                "main.swift",
            ],
            sources: ["BrewMDMInstallLifecycleMain.swift"]
        ),
        .executableTarget(
            name: "BrewMDMCommandObserver",
            dependencies: [
                "BrewMDMBuild",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ],
            path: "Sources/BrewMDMCommandObserver"
        ),
        .executableTarget(
            name: "BrewMDMContainmentExecutor",
            dependencies: [
                "BrewMDMDaemon",
                "BrewMDMDiagnostics",
                "BrewMDMEndpointLogStreaming",
                "BrewMDMLogging",
                "BrewMDMInventoryCollector",
                "BrewMDMMacOSProcess",
                "BrewMDMPolicy",
                "BrewMDMReportingTransport",
            ]
        ),
        .executableTarget(
            name: "BrewMDMUserAgent",
            path: "Sources/BrewMDMServiceLifecycle",
            exclude: [
                "BrewMDMServiceAccountLifecycle.swift",
                "DarwinBrewMDMServiceAccountSystem.swift",
            ],
            sources: ["BrewMDMUserAgentMain.swift"]
        ),
        .target(
            name: "BrewMDMXPC",
            dependencies: [
                "BrewMDMBuild",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .executableTarget(
            name: "BrewMDMRootHelper",
            dependencies: ["BrewMDMBuild", "BrewMDMDiagnostics", "BrewMDMLogging", "BrewMDMXPC"]
        ),
        .executableTarget(name: "BrewMDMCLI", dependencies: ["BrewMDMBuild", "BrewMDMXPC"]),
        .executableTarget(
            name: "BrewMDMApp",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMInventoryCoreTests",
            dependencies: [
                "BrewMDMInventoryCore",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMLoggingTests",
            dependencies: ["BrewMDMLogging"]
        ),
        .testTarget(
            name: "BrewMDMDiagnosticsTests",
            dependencies: ["BrewMDMDiagnostics", "BrewMDMLogging", .product(name: "BrewMDMProtocol", package: "protocol")]
        ),
        .testTarget(
            name: "BrewMDMInventoryCollectorTests",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMInventoryCollector",
                "BrewMDMMacOSProcess",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMMacOSProcessTests",
            dependencies: [
                "BrewMDMDaemon",
                "BrewMDMMacOSProcess",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMDeviceIdentityTests",
            dependencies: [
                "BrewMDMDeviceIdentity",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMEndpointLogStreamingTests",
            dependencies: [
                "BrewMDMEndpointLogStreaming",
                "BrewMDMDeviceIdentity",
                "BrewMDMLogging",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMReportingTransportTests",
            dependencies: [
                "BrewMDMReportingTransport",
                "BrewMDMDeviceIdentity",
                "BrewMDMInventoryCollector",
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMEnrollmentTransportTests",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMEnrollmentTransport",
                "BrewMDMDeviceIdentity",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMPolicyTests",
            dependencies: [
                "BrewMDMPolicy",
                .product(name: "BrewMDMProtocol", package: "protocol"),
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
                "BrewMDMBuild",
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
                "BrewMDMPolicy",
                "BrewMDMReportingTransport",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(name: "BrewMDMServiceLifecycleTests", dependencies: ["BrewMDMServiceLifecycle"]),
        .testTarget(name: "BrewMDMHomebrewOwnershipTests", dependencies: ["BrewMDMHomebrewOwnership"]),
        .testTarget(
            name: "BrewMDMXPCTests",
            dependencies: [
                "BrewMDMBuild",
                "BrewMDMXPC",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMRootHelperTests",
            dependencies: ["BrewMDMLogging", "BrewMDMRootHelper", "BrewMDMXPC"]
        ),
        .testTarget(name: "BrewMDMBuildTests", dependencies: ["BrewMDMBuild"]),
        .testTarget(
            name: "BrewMDMCLITests",
            dependencies: ["BrewMDMBuild", "BrewMDMCLI", "BrewMDMXPC"]
        ),
        // BrewMDMInventoryCollector is a *test-only* dependency here: the app never links the
        // collector. It is present so BrewMDMFirstRunTests can switch exhaustively over
        // HomebrewCommand and fail to compile if the first-run "four fixed read-only commands"
        // promise stops matching the commands the daemon actually runs.
        .testTarget(
            name: "BrewMDMAppTests",
            dependencies: ["BrewMDMApp", "BrewMDMInventoryCollector", "BrewMDMXPC"]
        ),
    ]
)
