// swift-tools-version:5.9
import Foundation
import PackageDescription

// Pro 功能的源码在 Sources/Photoview/Pro/，不在公开仓库里；有这个文件夹才编进去
let hasPro = FileManager.default.fileExists(atPath: Context.packageDirectory + "/Sources/Photoview/Pro")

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
        .executableTarget(
            name: "Flipic",
            dependencies: [
                "EpiczLUTCore", "EpiczExportPresetsCore", "LibraryPicksCore", "LibrarySelectionBatchCore",
                "PhotoSearchIndexCore", "PhotoKitProtocolCore", "CleanupCore"
            ],
            path: "Sources/Photoview",
            swiftSettings: [
                .unsafeFlags(["-Osize", "-cross-module-optimization"], .when(configuration: .release))
            ] + (hasPro ? [.define("FLIPIC_PRO")] : []),
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))
            ]
        ),
        .testTarget(name: "CleanupCoreTests", dependencies: ["CleanupCore"]),
        .testTarget(name: "FolderCleanupTests", dependencies: ["Flipic", "CleanupCore"]),
        .testTarget(name: "LivePhotoTests", dependencies: ["Flipic"]),
        .testTarget(name: "EpiczLUTCoreTests", dependencies: ["EpiczLUTCore"]),
        .testTarget(name: "EpiczExportPresetsCoreTests", dependencies: ["EpiczExportPresetsCore"]),
        .testTarget(name: "LibraryPicksCoreTests", dependencies: ["LibraryPicksCore"]),
        .testTarget(name: "LibrarySelectionBatchCoreTests", dependencies: ["LibrarySelectionBatchCore"]),
        .testTarget(name: "PhotoSearchIndexCoreTests", dependencies: ["PhotoSearchIndexCore"]),
        .testTarget(name: "PhotoKitProtocolCoreTests", dependencies: ["PhotoKitProtocolCore"])
    ]
)
