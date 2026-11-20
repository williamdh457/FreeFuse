// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MediaLibrary",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MediaLibrary", targets: ["MediaLibrary"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "MediaLibrary",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .testTarget(
            name: "MediaLibraryTests",
            dependencies: ["MediaLibrary"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
