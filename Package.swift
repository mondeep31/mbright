// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "mbright",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "mbright", path: "Sources/mbright",
                          linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreGraphics"), .linkedFramework("AppKit")])
    ]
)
