// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Observability",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "Observability",
            targets: [
                "Observability"
            ]
        )
    ],
    dependencies: [
        .package(
            url: "https://github.com/swift-webc/HTTP.git",
            branch: "master"
        ),
        .package(
            url: "https://github.com/swift-lco/Cryptography.git",
            branch: "master"
        ),
        .package(
            url: "https://github.com/swift-webc/Server.git",
            branch: "master"
        ),
        .package(
            url: "https://github.com/swift-sdk/Mail.git",
            branch: "master"
        ),
        .package(
            url: "https://github.com/swift-lco/Readers.git",
            branch: "master"
        ),
        .package(
            url: "https://github.com/swift-lco/Writers.git",
            branch: "master"
        ),
        .package(
            url: "https://github.com/swift-lco/IO.git",
            branch: "master"
        ),
        .package(
            url: "https://github.com/swift-lco/Sensitivity.git",
            branch: "master"
        )
    ],
    targets: [
        .target(
            name: "Observability",
            dependencies: [
                .product(
                    name: "HTTP",
                    package: "HTTP"
                ),
                .product(
                    name: "Cryptography",
                    package: "Cryptography"
                ),
                .product(
                    name: "Server",
                    package: "Server"
                ),
                .product(
                    name: "Mail",
                    package: "Mail"
                ),
                .product(
                    name: "MailFrame",
                    package: "Mail"
                ),
                .product(
                    name: "SMTP",
                    package: "Mail"
                ),
                .product(
                    name: "Readers",
                    package: "Readers"
                ),
                .product(
                    name: "Writers",
                    package: "Writers"
                ),
                .product(
                    name: "IO",
                    package: "IO"
                ),
                .product(
                    name: "Sensitivity",
                    package: "Sensitivity"
                )
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
