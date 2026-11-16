// swift-tools-version: 5.9
// Standalone spike package: runs a Python tool under the real ComputerSandboxProfile in enforce mode, with the
// real MacComputerEgressProxy source as its only network route. It depends on AstralCore by path and is not part of any CI target.
import PackageDescription

let package = Package(
    name: "SeatbeltEnforce",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../AstralCore")],
    targets: [
        .executableTarget(
            name: "seatbelt-spike",
            dependencies: [.product(name: "AstralCore", package: "AstralCore")],
            path: "Sources/seatbelt-spike")
    ]
)
