// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TypeFlow",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "TypeFlow", targets: ["TypeFlow"])
    ],
    targets: [
        .target(
            name: "CRimeShim",
            path: "Sources/CRimeShim",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "TypeFlow",
            dependencies: ["CRimeShim"],
            path: "Sources/TypeFlow",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("InputMethodKit"),
                .linkedFramework("Carbon")
            ]
        ),
        .testTarget(name: "TypeFlowTests", dependencies: ["TypeFlow"])
    ]
)
