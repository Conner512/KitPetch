// swift-tools-version: 5.10
import Foundation
import PackageDescription

// The packaging scripts also need the license and the tools in the upstream archive.
let localSDK = ".build/sparkle/2.11.0/Sparkle.xcframework"
let sdkURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(localSDK)
let sparkle: Target = FileManager.default.fileExists(atPath: sdkURL.path)
    ? .binaryTarget(name: "Sparkle", path: localSDK)
    : .binaryTarget(name: "Sparkle",
                    url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-for-Swift-Package-Manager.zip",
                    checksum: "f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15")

let package = Package(
    name: "KitPetch",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "KitPetch", targets: ["KitPetch"])],
    targets: [
        sparkle,
        .executableTarget(name: "KitPetch", dependencies: ["Sparkle"], resources: [.process("Resources")], linkerSettings: [
            .linkedLibrary("sqlite3"),
            .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
        ]),
        .testTarget(name: "KitPetchTests", dependencies: ["KitPetch"])
    ]
)
