// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "dot",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Dot", targets: ["Dot"]),
        .library(name: "DotCore", targets: ["DotCore"]),
    ],
    targets: [
        .target(
            name: "DotCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Objective-C, because only Objective-C can catch the exceptions
        // AVFAudio raises. ARC releases through an unwind only with the flag.
        .target(
            name: "DotAudioGuard",
            cSettings: [.unsafeFlags(["-fobjc-arc-exceptions"])],
            linkerSettings: [.linkedFramework("AVFAudio")]
        ),
        .executableTarget(
            name: "Dot",
            dependencies: ["DotCore", "DotAudioGuard"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "DotCoreTests",
            dependencies: ["DotCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "DotTests",
            dependencies: ["Dot", "DotCore", "DotAudioGuard"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
