// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AmbiCapture",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "AmbiCapture"),
              .testTarget(name: "AmbiCaptureTests", dependencies: ["AmbiCapture"])]
)
