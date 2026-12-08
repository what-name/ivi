// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "ivi-system",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
        .package(url: "https://github.com/ejbills/mediaremote-adapter.git", revision: "a6d707dd19f1204b831531760b116b621afe7a6b"),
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
                .product(name: "MediaRemoteAdapter", package: "mediaremote-adapter"),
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
