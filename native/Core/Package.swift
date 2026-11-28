// swift-tools-version: 6.4

import PackageDescription

// Swift 6 language mode enables complete strict concurrency checking.
let package = Package(
    name: "GodsEyeCore",
    platforms: [.macOS(.v15), .iOS("27.1")],
    products: [.library(name: "GodsEyeCore", targets: ["GodsEyeCore"])],
    targets: [
        .target(
            name: "GodsEyeCore",
            swiftSettings: [.treatAllWarnings(as: .error)]
        ),
        .testTarget(
            name: "GodsEyeCoreTests",
            dependencies: ["GodsEyeCore"],
            swiftSettings: [.treatAllWarnings(as: .error)]
        ),
    ],
    swiftLanguageModes: [.v6]
)
