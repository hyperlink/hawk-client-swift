// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "HawkClient",
    platforms: [
        .macOS(.v12), .iOS(.v16), .tvOS(.v13)
    ],
    products: [
        // Products define the executables and libraries a package produces, and make them visible to other packages.
        .library(
            name: "HawkClient",
            targets: ["HawkClient"]),
    ],
    dependencies: [
        .package(url: "https://github.com/daltoniam/Starscream.git", .upToNextMinor(from: "4.0.6")),
        .package(url: "https://github.com/SwiftyJSON/SwiftyJSON.git", from: "5.0.1"),
    ],
    targets: [
        // Targets are the basic building blocks of a package. A target can define a module or a test suite.
        // Targets can depend on other targets in this package, and on products in packages this package depends on.
        .target(
            name: "HawkClient",
            dependencies: ["Starscream", "SwiftyJSON"]),
        .testTarget(
            name: "HawkClientTests",
            dependencies: ["HawkClient", "Starscream"]),
    ],
    swiftLanguageModes: [.v6]
)
