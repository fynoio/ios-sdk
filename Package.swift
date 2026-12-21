// swift-tools-version: 6.0
// Swift 6 toolchain (Xcode 16+) is required, matching `swift_version = "6.0"` in the podspec.

import PackageDescription

let package = Package(
    name: "fyno",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        // Single product for apps and Notification Service Extensions.
        // Dynamic so that an app and its extension share one copy of the SDK.
        // Exposes two modules:
        //   - `fyno`          : the SDK itself
        //   - `fyno_push_ios` : compatibility shim matching the CocoaPods module name,
        //                       so code written for the pod (`import fyno_push_ios`) compiles unchanged.
        .library(
            name: "fyno",
            type: .dynamic,
            targets: ["fyno", "fyno_push_ios"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/SwiftyJSON/SwiftyJSON.git", from: "5.0.0"),
        .package(url: "https://github.com/ccgus/fmdb", from: "2.7.8"),
    ],
    targets: [
        .target(
            name: "fyno",
            dependencies: [
                .product(name: "SwiftyJSON", package: "SwiftyJSON"),
                .product(name: "FMDB", package: "fmdb"),
            ]
        ),
        .target(
            name: "fyno_push_ios",
            dependencies: ["fyno"]
        ),
        .testTarget(
            name: "fynoTests",
            dependencies: ["fyno"]
        ),
    ]
)
