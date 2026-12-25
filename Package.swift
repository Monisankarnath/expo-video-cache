// swift-tools-version:5.9
// Development only: lets `swift test` run the iOS proxy's tests on macOS.
// Apps consume this library through ios/ExpoVideoCache.podspec, not this package.
import PackageDescription

let package = Package(
    name: "ExpoVideoCache",
    platforms: [.macOS(.v12), .iOS(.v15)],
    targets: [
        .target(
            name: "ExpoVideoCache",
            path: "ios",
            // The Expo module wrapper needs ExpoModulesCore, which only exists in an app build.
            exclude: ["ExpoVideoCacheModule.swift", "ExpoVideoCache.podspec"]
        ),
        .testTarget(name: "ExpoVideoCacheTests", dependencies: ["ExpoVideoCache"], path: "tests/ios"),
    ]
)
