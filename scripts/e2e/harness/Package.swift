// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TermFlowE2EHarness",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        .package(name: "TermFlow", path: "../../..")
    ],
    targets: [
        .executableTarget(
            name: "TermFlowE2EHarness",
            dependencies: [
                .product(name: "TermFlowCore", package: "TermFlow"),
                .product(name: "TermFlowEngine", package: "TermFlow"),
                .product(name: "TermFlowUI", package: "TermFlow")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        )
    ]
)
