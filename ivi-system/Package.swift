// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "ivi-system",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "DDCBridge",
            path: "Sources/DDCBridge",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "ivi-system",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                "DDCBridge",
            ],
            path: "Sources",
            exclude: ["DDCBridge"],
            linkerSettings: [
                .unsafeFlags(["-F/System/Library/PrivateFrameworks", "-framework", "DisplayServices"]),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreDisplay"),
            ]
        ),
    ]
)
