// swift-tools-version:5.9
import Foundation
import PackageDescription

// Pro 功能的源码在 Sources/Photoview/Pro/，不在公开仓库里；有这个文件夹才编进去
let hasPro = FileManager.default.fileExists(atPath: Context.packageDirectory + "/Sources/Photoview/Pro")
// Hardened ad-hoc builds cannot load a third-party framework. The distribution
// scripts enable Sparkle when they can sign all nested code with the app identity.
let sparkle = ProcessInfo.processInfo.environment["EPICZ_SPARKLE"] == "1"

var appDependencies: [Target.Dependency] = [
    "EpiczLUTCore", "EpiczExportPresetsCore", "LibraryPicksCore", "LibrarySelectionBatchCore",
    "PhotoSearchIndexCore", "PhotoKitProtocolCore", "CleanupCore", "EpiczXMPCore", "EpiczIngestCore",
    "EpiczCommandCore", "EpiczWorkflowCore"
]
var appSwiftSettings: [SwiftSetting] = [
    .unsafeFlags(["-Osize", "-cross-module-optimization"], .when(configuration: .release))
]
var appLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))
]
var binaryTargets: [Target] = []
if hasPro { appSwiftSettings.append(.define("FLIPIC_PRO")) }
if sparkle {
    appDependencies.append("Sparkle")
    appSwiftSettings.append(.define("EPICZ_SPARKLE"))
    appLinkerSettings.append(.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]))
    binaryTargets.append(.binaryTarget(
        name: "Sparkle",
        url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-for-Swift-Package-Manager.zip",
        checksum: "f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15"
    ))
}

let package = Package(
    name: "Flipic",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "EpiczLUTCore"),
        .target(name: "EpiczExportPresetsCore", dependencies: ["EpiczLUTCore"]),
        .target(name: "LibraryPicksCore"),
        .target(name: "LibrarySelectionBatchCore"),
        .target(name: "PhotoSearchIndexCore"),
        .target(name: "PhotoKitProtocolCore"),
        .target(name: "CleanupCore"),
        .target(name: "EpiczXMPCore"),
        .target(name: "EpiczIngestCore"),
        .target(name: "EpiczCommandCore"),
        .target(name: "EpiczWorkflowCore"),
        .executableTarget(
            name: "Flipic",
            dependencies: appDependencies,
            path: "Sources/Photoview",
            swiftSettings: appSwiftSettings,
            linkerSettings: appLinkerSettings
        ),
        .testTarget(name: "CleanupCoreTests", dependencies: ["CleanupCore"]),
        .testTarget(name: "FolderCleanupTests", dependencies: ["Flipic", "CleanupCore"]),
        .testTarget(name: "LivePhotoTests", dependencies: ["Flipic"]),
        .testTarget(name: "EpiczLUTCoreTests", dependencies: ["EpiczLUTCore"]),
        .testTarget(name: "EpiczExportPresetsCoreTests", dependencies: ["EpiczExportPresetsCore"]),
        .testTarget(name: "LibraryPicksCoreTests", dependencies: ["LibraryPicksCore"]),
        .testTarget(name: "LibrarySelectionBatchCoreTests", dependencies: ["LibrarySelectionBatchCore"]),
        .testTarget(name: "PhotoSearchIndexCoreTests", dependencies: ["PhotoSearchIndexCore"]),
        .testTarget(name: "PhotoKitProtocolCoreTests", dependencies: ["PhotoKitProtocolCore"]),
        .testTarget(name: "EpiczXMPCoreTests", dependencies: ["EpiczXMPCore"]),
        .testTarget(name: "EpiczIngestCoreTests", dependencies: ["EpiczIngestCore"]),
        .testTarget(name: "EpiczCommandCoreTests", dependencies: ["EpiczCommandCore"]),
        .testTarget(name: "EpiczWorkflowCoreTests", dependencies: ["EpiczWorkflowCore"])
    ] + binaryTargets
)
