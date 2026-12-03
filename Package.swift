// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TermFlow",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TermFlowCore", targets: ["TermFlowCore"]),
        .library(name: "TermFlowEngine", targets: ["TermFlowEngine"]),
        .library(name: "TermFlowUI", targets: ["TermFlowUI"]),
        .executable(name: "TermFlow", targets: ["TermFlow"])
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.0")
    ],
    targets: [
        .target(
            name: "TermFlowCore",
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        .target(
            name: "TermFlowEngine",
            dependencies: ["TermFlowCore"]
        ),
        .target(
            name: "TermFlowUI",
            dependencies: [
                "TermFlowCore",
                "TermFlowEngine",
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .executableTarget(
            name: "TermFlow",
            dependencies: [
                "TermFlowCore",
                "TermFlowEngine",
                "TermFlowUI"
            ],
            path: "Sources/TermFlow"
        ),
        .testTarget(
            name: "TermFlowCoreTests",
            dependencies: ["TermFlowCore"]
        ),
        .testTarget(
            name: "TermFlowEngineTests",
            dependencies: ["TermFlowEngine", "TermFlowCore"]
        ),
        .testTarget(
            name: "TermFlowUITests",
            dependencies: ["TermFlowUI", "TermFlowEngine", "TermFlowCore"]
        )
    ]
)
