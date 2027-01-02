// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "OpenCodeKit",
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: [.library(name: "OpenCodeKit", targets: ["OpenCodeKit"])],
    targets: [
        .target(name: "OpenCodeKit", resources: [.process("Resources"), .copy("Terminal"), .copy("VoiceSamples")],
                linkerSettings: [.linkedFramework("AVKit")]),
        .testTarget(name: "OpenCodeKitTests", dependencies: ["OpenCodeKit"],
                    linkerSettings: [.linkedFramework("AVKit")])
    ]
)
