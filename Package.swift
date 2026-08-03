// swift-tools-version: 6.1

import PackageDescription

let protocolRevision = "77c80e3f92452102a10d113a2506862fc10cff5f"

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
    ]
)
