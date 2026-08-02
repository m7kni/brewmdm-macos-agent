// swift-tools-version: 6.1

import PackageDescription

let protocolRevision = "3414134de57eb616a0243371e5d6a9999dc2e11e"

let package = Package(
    name: "BrewMDMMacOSAgent",
    platforms: [
        .macOS("26.0"),
    ],
    products: [
        .library(name: "BrewMDMInventoryCore", targets: ["BrewMDMInventoryCore"]),
        .library(name: "BrewMDMInventoryCollector", targets: ["BrewMDMInventoryCollector"]),
        .library(name: "BrewMDMMacOSProcess", targets: ["BrewMDMMacOSProcess"]),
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
    ]
)
