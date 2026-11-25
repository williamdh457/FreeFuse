// swift-tools-version: 6.0
import PackageDescription
import Foundation

let brewInclude = "/opt/homebrew/include"
let doviLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".build/dovi").path
let brewLib = "/opt/homebrew/lib"

let package = Package(
    name: "FuseCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "FuseCore", targets: ["FuseCore"]),
        .library(name: "FreeFuseBackend", targets: ["FreeFuseBackend"]),
        .executable(name: "freefuse-backend-cli", targets: ["freefuse-backend-cli"]),
        .executable(name: "fusecore-cli", targets: ["fusecore-cli"]),
    ],
    dependencies: [.package(path: "Packages/MediaLibrary"), .package(path: "Packages/MediaSources")],
    targets: [
        .systemLibrary(name: "CDoviBridge", path: "Sources/CDoviBridge"),
        .systemLibrary(name: "CFFmpeg", path: "Sources/CFFmpeg"),
        .systemLibrary(name: "CLibass", path: "Sources/CLibass"),
        .target(
            name: "FuseCore",
            dependencies: ["CFFmpeg", "CLibass", "CDoviBridge"],
            path: "Sources/FuseCore",
            resources: [.copy("Render/Shaders")],
            swiftSettings: [
                .unsafeFlags(["-Xcc", "-I\(brewInclude)"]),
                .swiftLanguageMode(.v5),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(doviLib)", "-L\(brewLib)", "-Xlinker", "-rpath", "-Xlinker", brewLib]),
                .linkedFramework("Metal"), .linkedFramework("MetalFX"), .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"), .linkedFramework("CoreMedia"), .linkedFramework("AVFoundation"),
                .linkedFramework("QuartzCore"), .linkedFramework("AppKit"), .linkedFramework("MetalPerformanceShaders"),
            ]
        ),
        .executableTarget(
            name: "fusecore-cli",
            dependencies: ["FuseCore"],
            path: "Sources/fusecore-cli",
            swiftSettings: [.unsafeFlags(["-Xcc", "-I\(brewInclude)"]), .swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-L\(doviLib)", "-L\(brewLib)", "-Xlinker", "-rpath", "-Xlinker", brewLib])]
        ),
        .target(name: "FreeFuseBackend", dependencies: ["FuseCore", .product(name: "MediaLibrary", package: "MediaLibrary"), .product(name: "MediaSources", package: "MediaSources")],
                swiftSettings: [.unsafeFlags(["-Xcc", "-I\(brewInclude)"]), .swiftLanguageMode(.v5)],
                linkerSettings: [.unsafeFlags(["-L\(doviLib)", "-L\(brewLib)", "-Xlinker", "-rpath", "-Xlinker", brewLib])]),
        .executableTarget(name: "freefuse-backend-cli", dependencies: ["FreeFuseBackend"],
                swiftSettings: [.unsafeFlags(["-Xcc", "-I\(brewInclude)"]), .swiftLanguageMode(.v5)],
                linkerSettings: [.unsafeFlags(["-L\(doviLib)", "-L\(brewLib)", "-Xlinker", "-rpath", "-Xlinker", brewLib])]),
        .testTarget(name: "BackendTests", dependencies: ["FreeFuseBackend"],
                swiftSettings: [.unsafeFlags(["-Xcc", "-I\(brewInclude)"]), .swiftLanguageMode(.v5)],
                linkerSettings: [.unsafeFlags(["-L\(doviLib)", "-L\(brewLib)", "-Xlinker", "-rpath", "-Xlinker", brewLib])]),
        .testTarget(
            name: "FuseCoreTests",
            dependencies: ["FuseCore"],
            path: "Tests/FuseCoreTests",
            swiftSettings: [.unsafeFlags(["-Xcc", "-I\(brewInclude)"]), .swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-L\(doviLib)", "-L\(brewLib)", "-Xlinker", "-rpath", "-Xlinker", brewLib])]
        ),
    ]
)
