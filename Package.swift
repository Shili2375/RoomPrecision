// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "RoomPrecision",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "RoomCore", targets: ["RoomCore"]),
        .executable(name: "roomprecision", targets: ["RoomCLI"])
    ],
    targets: [
        .target(name: "RoomReconstructionNative", exclude: ["vendor/LICENSE", "vendor/README.md"],
                cxxSettings: [.define("XA_MULTITHREADED", to: "0")]),
        .target(name: "RoomCore", dependencies: ["RoomReconstructionNative"]),
        .executableTarget(name: "RoomCLI", dependencies: ["RoomCore"]),
        .testTarget(name: "RoomCoreTests", dependencies: ["RoomCore"])
    ],
    cxxLanguageStandard: .cxx17
)
