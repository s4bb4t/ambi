// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "homeNET",
    platforms: [.macOS("26.0")],
    dependencies: [.package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.30.0")],
    targets: [.executableTarget(name: "homeNET", dependencies: [
        .product(name: "SwiftProtobuf", package: "swift-protobuf")
    ], swiftSettings: [.define("HOMENET")])]
)
