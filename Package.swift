// swift-tools-version: 5.9
import Foundation
import PackageDescription

let sourceDirectories = ["PacketBridge", "SnapshotStore", "ProfileStore", "CloudSync"]
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let excluded = try FileManager.default.contentsOfDirectory(atPath: root.path).filter {
    !$0.hasPrefix(".") && !sourceDirectories.contains($0) && !["Package.swift", "Package.resolved"].contains($0)
}

let package = Package(
    name: "PacketBridge",
    platforms: [.iOS("18.0"), .macOS(.v13)],
    products: [.library(name: "PacketBridge", targets: ["PacketBridge"])],
    dependencies: [.package(url: "https://github.com/jpsim/Yams.git", revision: "a27b21e0c81c5bf42049b897a62aaf387e80f279")],
    targets: [
        .binaryTarget(name: "MihomoBridge", path: "build/MihomoBridge.xcframework"),
        .target(
            name: "PacketBridge",
            dependencies: ["MihomoBridge", .product(name: "Yams", package: "Yams")],
            path: ".",
            exclude: excluded,
            sources: sourceDirectories,
            linkerSettings: [.linkedLibrary("resolv")]
        ),
    ]
)
