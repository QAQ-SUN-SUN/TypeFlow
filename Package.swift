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
        .executableTarget(
            name: "TypeFlow",
            path: "Sources/TypeFlow",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("InputMethodKit"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
