// swift-tools-version: 6.1

import PackageDescription

let protocolRevision = "2de877d63d181319781532299f51084d3b33323e"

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
    ],
    dependencies: [
        .package(
            url: "https://github.com/brewmdm/protocol.git",
            revision: protocolRevision
        ),
    ],
    targets: [
        .target(
            name: "BrewMDMInventoryCore",
            dependencies: [
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMInventoryCollector",
            dependencies: [
                "BrewMDMInventoryCore",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMMacOSProcess",
            dependencies: ["BrewMDMInventoryCollector"]
        ),
        .target(
            name: "BrewMDMDeviceIdentity",
            dependencies: [
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMReportingTransport",
            dependencies: [
                "BrewMDMDeviceIdentity",
                "BrewMDMInventoryCollector",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .target(
            name: "BrewMDMEnrollmentTransport",
            dependencies: [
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
        .testTarget(
            name: "BrewMDMInventoryCoreTests",
            dependencies: [
                "BrewMDMInventoryCore",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMInventoryCollectorTests",
            dependencies: [
                "BrewMDMInventoryCollector",
                "BrewMDMMacOSProcess",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMMacOSProcessTests",
            dependencies: ["BrewMDMMacOSProcess"]
        ),
        .testTarget(
            name: "BrewMDMDeviceIdentityTests",
            dependencies: [
                "BrewMDMDeviceIdentity",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMReportingTransportTests",
            dependencies: [
                "BrewMDMReportingTransport",
                "BrewMDMDeviceIdentity",
                "BrewMDMInventoryCollector",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMEnrollmentTransportTests",
            dependencies: [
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
    ]
)
