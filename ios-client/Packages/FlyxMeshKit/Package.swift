// swift-tools-version: 5.10
import Foundation
import PackageDescription

// A separately built XCFramework is optional; the default graph has no binary or network dependencies.
let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let framework = ["Libbox.xcframework", "build/Libbox.xcframework"].first {
    FileManager.default.fileExists(atPath: packageDirectory.appendingPathComponent($0).path)
}
let libboxDependency: [Target.Dependency] = framework == nil ? [] : [.target(name: "Libbox", condition: .when(platforms: [.iOS]))]
let binaryTargets: [Target] = framework.map { [.binaryTarget(name: "Libbox", path: $0)] } ?? []

let package = Package(
    name: "FlyxMeshKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "FlyxMeshKit", targets: ["FlyxMeshKit"])],
    targets: [
        .target(name: "FlyxMeshKit", dependencies: libboxDependency),
        .testTarget(name: "FlyxMeshKitTests", dependencies: ["FlyxMeshKit"])
    ] + binaryTargets
)
