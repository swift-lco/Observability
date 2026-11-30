// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "ObservabilityTests",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "t_observability",
            targets: ["ObservabilityTestFlows"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/swift-tooling/TestFlows.git", branch: "master"),
        .package(path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "ObservabilityTestFlows",
            dependencies: [
                .product(name: "Observability", package: "Observability"),
                .product(name: "TestFlows", package: "TestFlows"),
            ]
        ),
    ]
)
