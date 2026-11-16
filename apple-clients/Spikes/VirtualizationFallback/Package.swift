// swift-tools-version: 5.9
// SwiftPM manifest for the Virtualization.framework executor spike: a pure core library (policy and console framing) and the vzspike tool.
// Scripts/build-and-sign.sh builds the tool and ad-hoc signs it with Resources/vzspike.entitlements.
import PackageDescription

let package = Package(
    name: "VirtualizationFallback",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "vzspike", targets: ["vzspike"])],
    targets: [
        .target(name: "VZSpikeCore"),
        .executableTarget(name: "vzspike", dependencies: ["VZSpikeCore"]),
        .testTarget(name: "VZSpikeCoreTests", dependencies: ["VZSpikeCore"]),
    ]
)
