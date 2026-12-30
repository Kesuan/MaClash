// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MaClash",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "ConcordKit", targets: ["ConcordKit"]),
        .library(name: "CoreSupervisor", targets: ["CoreSupervisor"]),
        .executable(name: "MaClash", targets: ["MaClash"]),
        .executable(name: "MaClashHelper", targets: ["MaClashHelper"]),
    ],
    targets: [
        .target(name: "ConcordKit", path: "Sources/ConcordKit"),
        .target(name: "CoreSupervisor", dependencies: ["ConcordKit"], path: "Sources/CoreSupervisor"),
        .target(name: "AppCore", dependencies: ["ConcordKit", "CoreSupervisor"], path: "Sources/AppCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "MaClash", dependencies: ["ConcordKit", "CoreSupervisor", "AppCore"], path: "Sources/MaClash"),
        .executableTarget(name: "MaClashHelper", dependencies: ["AppCore"], path: "Sources/MaClashHelper"),
        .testTarget(name: "ConcordKitTests", dependencies: ["ConcordKit"], path: "Tests/ConcordKitTests"),
        .testTarget(name: "CoreSupervisorTests", dependencies: ["CoreSupervisor", "ConcordKit"], path: "Tests/CoreSupervisorTests"),
        .testTarget(name: "AppCoreTests", dependencies: ["AppCore", "CoreSupervisor", "ConcordKit"], path: "Tests/AppCoreTests"),
    ]
)
