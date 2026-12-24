// swift-tools-version: 6.2
// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import PackageDescription

let package = Package(
    name: "MyZT",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "myZT", targets: ["MyZT"])
    ],
    targets: [
        .executableTarget(
            name: "MyZT",
            path: "Sources/MyZT",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MyZTTests",
            dependencies: ["MyZT"],
            path: "Tests/MyZTTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
