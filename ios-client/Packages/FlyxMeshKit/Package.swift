// swift-tools-version: 5.10
import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let framework = ["FlyxCore.xcframework", "build/FlyxCore.xcframework",
                 "Libbox.xcframework", "build/Libbox.xcframework"].first {
    FileManager.default.fileExists(atPath: packageDirectory.appendingPathComponent($0).path)
}
let binary = framework.map { (name: URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent, path: $0) }
let coreDependency: [Target.Dependency] = binary.map { [.target(name: $0.name, condition: .when(platforms: [.iOS]))] } ?? []
let binaryTargets: [Target] = binary.map { [.binaryTarget(name: $0.name, path: $0.path)] } ?? []
let yaml: Target.Dependency = .product(name: "Yams", package: "Yams")

let package = Package(
    name: "FlyxMeshKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "FlyxMeshKit", targets: ["FlyxMeshKit"])],
    dependencies: [.package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2")],
    targets: [
        .target(name: "FlyxMeshKit", dependencies: coreDependency + [yaml]),
        .testTarget(name: "FlyxMeshKitTests", dependencies: ["FlyxMeshKit", yaml])
    ] + binaryTargets
)
