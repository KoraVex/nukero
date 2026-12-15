// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NukeroApp",
    defaultLocalization: "ru",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "NukeroApp", targets: ["NukeroApp"]),
        .executable(name: "nukero-netwatch", targets: ["NukeroNetWatch"]),
        .executable(name: "nukero-cli", targets: ["NukeroCLI"]),
        .executable(name: "nukero-probe", targets: ["NukeroProbe"])
    ],
    targets: [
        .systemLibrary(
            name: "CZlib",
            path: "Sources/CZlib"
        ),
        .target(
            name: "NukeroSchema",
            path: "Sources/NukeroSchema"
        ),
        .target(
            name: "CoreRuntime",
            dependencies: ["NukeroSchema"],
            path: "Sources/CoreRuntime"
        ),
        .target(
            name: "NetWatchCore",
            dependencies: ["NukeroSchema", "CoreRuntime"],
            path: "Sources/NetWatchCore"
        ),
        .target(
            name: "SysNetCore",
            dependencies: ["NukeroSchema", "CoreRuntime"],
            path: "Sources/SysNetCore"
        ),
        .target(
            name: "BypassProbeCore",
            dependencies: ["NukeroSchema", "CoreRuntime"],
            path: "Sources/BypassProbeCore"
        ),
        .target(
            name: "StateCore",
            dependencies: ["NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore"],
            path: "Sources/StateCore"
        ),
        .target(
            name: "RoutingCore",
            dependencies: ["NukeroSchema", "CoreRuntime", "SysNetCore", "StateCore"],
            path: "Sources/RoutingCore"
        ),
        .target(
            name: "LanCore",
            dependencies: ["NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore"],
            path: "Sources/LanCore"
        ),
        .target(
            name: "ServerCore",
            dependencies: ["NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "CZlib"],
            path: "Sources/ServerCore"
        ),
        .target(
            name: "LifecycleCore",
            dependencies: ["NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "ServerCore"],
            path: "Sources/LifecycleCore"
        ),
        .target(
            name: "SandboxCore",
            dependencies: ["NukeroSchema", "CoreRuntime", "SysNetCore", "StateCore", "LanCore"],
            path: "Sources/SandboxCore"
        ),
        .target(
            name: "DiagnosticsCore",
            dependencies: ["NukeroSchema", "CoreRuntime", "SysNetCore", "StateCore", "NetWatchCore", "LanCore", "SandboxCore"],
            path: "Sources/DiagnosticsCore"
        ),
        .executableTarget(
            name: "NukeroApp",
            dependencies: ["NukeroSchema"],
            path: "Sources/NukeroApp",
            resources: [
                .process("Resources/sakuga_toggle_frames.webp"),
                // Copied as-is and read by L10n: whether SwiftPM compiles a String Catalog into
                // .lproj depends on the toolchain (macos-15 runners only copy it).
                .copy("Resources/Localizable.xcstrings")
            ]
        ),
        .executableTarget(
            name: "NukeroNetWatch",
            dependencies: [
                "NukeroSchema", "CoreRuntime", "NetWatchCore",
                "SysNetCore", "ServerCore", "LifecycleCore"
            ],
            path: "Sources/NukeroNetWatch"
        ),
        .executableTarget(
            name: "NukeroCLI",
            dependencies: [
                "NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore",
                "StateCore", "NetWatchCore", "RoutingCore", "LanCore", "ServerCore",
                "LifecycleCore", "SandboxCore", "DiagnosticsCore"
            ],
            path: "Sources/NukeroCLI"
        ),
        .executableTarget(
            name: "NukeroProbe",
            dependencies: ["NukeroSchema", "CoreRuntime", "BypassProbeCore"],
            path: "Sources/NukeroProbe"
        ),
        .testTarget(
            name: "NukeroAppTests",
            dependencies: ["NukeroApp", "NukeroSchema"],
            path: "Tests/NukeroAppTests"
        ),
        .testTarget(
            name: "NetWatchCoreTests",
            dependencies: ["NetWatchCore", "NukeroSchema"],
            path: "Tests/NetWatchCoreTests"
        ),
        .testTarget(
            name: "SysNetCoreTests",
            dependencies: ["SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/SysNetCoreTests"
        ),
        .testTarget(
            name: "CoreRuntimeTests",
            dependencies: ["CoreRuntime", "NukeroSchema"],
            path: "Tests/CoreRuntimeTests"
        ),
        .testTarget(
            name: "BypassProbeCoreTests",
            dependencies: ["BypassProbeCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/BypassProbeCoreTests"
        ),
        .testTarget(
            name: "StateCoreTests",
            dependencies: ["StateCore", "BypassProbeCore", "SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/StateCoreTests"
        ),
        .testTarget(
            name: "RoutingCoreTests",
            dependencies: ["RoutingCore", "StateCore", "SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/RoutingCoreTests"
        ),
        .testTarget(
            name: "LanCoreTests",
            dependencies: ["LanCore", "BypassProbeCore", "StateCore", "SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/LanCoreTests"
        ),
        .testTarget(
            name: "DiagnosticsCoreTests",
            dependencies: ["DiagnosticsCore", "SandboxCore", "LanCore", "NetWatchCore", "StateCore", "SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/DiagnosticsCoreTests"
        ),
        .testTarget(
            name: "ServerCoreTests",
            dependencies: ["ServerCore", "RoutingCore", "StateCore", "BypassProbeCore", "SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/ServerCoreTests"
        ),
        .testTarget(
            name: "LifecycleCoreTests",
            dependencies: ["LifecycleCore", "ServerCore", "RoutingCore", "StateCore", "BypassProbeCore", "SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/LifecycleCoreTests"
        ),
        .testTarget(
            name: "SandboxCoreTests",
            dependencies: ["SandboxCore", "LanCore", "StateCore", "SysNetCore", "CoreRuntime", "NukeroSchema"],
            path: "Tests/SandboxCoreTests"
        ),
        .testTarget(
            name: "ContractTests",
            dependencies: ["NukeroSchema", "CoreRuntime"],
            path: "Tests/ContractTests"
        )
    ]
)
