// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClipNestCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "ClipNestCore",
            targets: ["ClipNestCore"]
        ),
    ],
    targets: [
        .systemLibrary(name: "ClipNestSQLite"),
        .binaryTarget(
            name: "ClipNestCoreFFI",
            path: "Binaries/ClipNestCoreFFI.xcframework"
        ),
        .target(
            name: "ClipNestCore",
            dependencies: ["ClipNestCoreFFI", "ClipNestSQLite"],
            path: "Sources/ClipNestCore"
        ),
        .testTarget(
            name: "ClipNestCoreTests",
            dependencies: ["ClipNestCore"],
            path: "Tests/ClipNestCoreTests"
        ),
    ]
)
