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
        .systemLibrary(name: "CLibSSH2", pkgConfig: "libssh2", providers: [.brew(["libssh2"])]),
        .target(
            name: "MediaSources",
            dependencies: ["CCurl", "CLibSSH2"],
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
