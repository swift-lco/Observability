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
        .package(url: "https://github.com/swift-lco/Readers.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Writers.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/IO.git", branch: "master"),
    ],
    targets: [
        .executableTarget(
            name: "ObservabilityTestFlows",
            dependencies: [
                .product(name: "Observability", package: "Observability"),
                .product(name: "Readers", package: "Readers"),
                .product(name: "Writers", package: "Writers"),
                .product(name: "IO", package: "IO"),
                .product(name: "TestFlows", package: "TestFlows"),
            ]
        ),
    ]
)
