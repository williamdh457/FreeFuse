// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MediaSources",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MediaSources", targets: ["MediaSources"]),
    ],
    targets: [
        // System libcurl (FTP/FTPS); ships with macOS, nothing downloaded.
        .systemLibrary(name: "CCurl", path: "Sources/CCurl"),
        .target(
            name: "MediaSources",
            dependencies: ["CCurl"],
            linkerSettings: [
                .linkedFramework("NetFS"),
                .linkedFramework("Security"),
                .linkedFramework("Network"),
            ]
        ),
        .testTarget(
            name: "MediaSourcesTests",
            dependencies: ["MediaSources"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
