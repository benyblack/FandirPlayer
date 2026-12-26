// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FandirPlayer",
    platforms: [.macOS(.v14), .iOS(.v18), .tvOS(.v18)],
    products: [.library(name: "FandirPlayer", targets: ["FandirPlayer"])],
    targets: [
        .binaryTarget(name: "CFandir", path: "Vendor/CFandir.xcframework"),
        .target(name: "FandirPlayer", dependencies: ["CFandir"], linkerSettings: [
            .linkedLibrary("z"), .linkedFramework("Security"), .linkedFramework("CoreFoundation")
        ]),
        .testTarget(name: "FandirPlayerTests", dependencies: ["FandirPlayer", "CFandir"], path: "Tests/Apple")
    ]
)
