// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VPNGuardApp",
    defaultLocalization: "ru",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "VPNGuardApp", targets: ["VPNGuardApp"]),
        .executable(name: "vpnguard-netwatch", targets: ["VPNGuardNetWatch"]),
        .executable(name: "vpnguard-cli", targets: ["VPNGuardCLI"]),
        .executable(name: "vpnguard-probe", targets: ["VPNGuardProbe"])
    ],
    targets: [
        .systemLibrary(
            name: "CZlib",
            path: "Sources/CZlib"
        ),
        .target(
            name: "VPNGuardSchema",
            path: "Sources/VPNGuardSchema"
        ),
        .target(
            name: "CoreRuntime",
            dependencies: ["VPNGuardSchema"],
            path: "Sources/CoreRuntime"
        ),
        .target(
            name: "NetWatchCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime"],
            path: "Sources/NetWatchCore"
        ),
        .target(
            name: "SysNetCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime"],
            path: "Sources/SysNetCore"
        ),
        .target(
            name: "BypassProbeCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime"],
            path: "Sources/BypassProbeCore"
        ),
        .target(
            name: "StateCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore"],
            path: "Sources/StateCore"
        ),
        .target(
            name: "RoutingCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "StateCore"],
            path: "Sources/RoutingCore"
        ),
        .target(
            name: "LanCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore"],
            path: "Sources/LanCore"
        ),
        .target(
            name: "ServerCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "CZlib"],
            path: "Sources/ServerCore"
        ),
        .target(
            name: "LifecycleCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "ServerCore"],
            path: "Sources/LifecycleCore"
        ),
        .target(
            name: "SandboxCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "StateCore", "LanCore"],
            path: "Sources/SandboxCore"
        ),
        .target(
            name: "DiagnosticsCore",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "StateCore", "NetWatchCore", "LanCore", "SandboxCore"],
            path: "Sources/DiagnosticsCore"
        ),
        .executableTarget(
            name: "VPNGuardApp",
            dependencies: ["VPNGuardSchema"],
            path: "Sources/VPNGuardApp",
            resources: [
                .process("Resources/sakuga_toggle_frames.webp"),
                // Copied as-is and read by L10n: whether SwiftPM compiles a String Catalog into
                // .lproj depends on the toolchain (macos-15 runners only copy it).
                .copy("Resources/Localizable.xcstrings")
            ]
        ),
        .executableTarget(
            name: "VPNGuardNetWatch",
            dependencies: [
                "VPNGuardSchema", "CoreRuntime", "NetWatchCore",
                "SysNetCore", "ServerCore", "LifecycleCore"
            ],
            path: "Sources/VPNGuardNetWatch"
        ),
        .executableTarget(
            name: "VPNGuardCLI",
            dependencies: [
                "VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore",
                "StateCore", "NetWatchCore", "RoutingCore", "LanCore", "ServerCore",
                "LifecycleCore", "SandboxCore", "DiagnosticsCore"
            ],
            path: "Sources/VPNGuardCLI"
        ),
        .executableTarget(
            name: "VPNGuardProbe",
            dependencies: ["VPNGuardSchema", "CoreRuntime", "BypassProbeCore"],
            path: "Sources/VPNGuardProbe"
        ),
        .testTarget(
            name: "VPNGuardAppTests",
            dependencies: ["VPNGuardApp", "VPNGuardSchema"],
            path: "Tests/VPNGuardAppTests"
        ),
        .testTarget(
            name: "NetWatchCoreTests",
            dependencies: ["NetWatchCore", "VPNGuardSchema"],
            path: "Tests/NetWatchCoreTests"
        ),
        .testTarget(
            name: "SysNetCoreTests",
            dependencies: ["SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/SysNetCoreTests"
        ),
        .testTarget(
            name: "CoreRuntimeTests",
            dependencies: ["CoreRuntime", "VPNGuardSchema"],
            path: "Tests/CoreRuntimeTests"
        ),
        .testTarget(
            name: "BypassProbeCoreTests",
            dependencies: ["BypassProbeCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/BypassProbeCoreTests"
        ),
        .testTarget(
            name: "StateCoreTests",
            dependencies: ["StateCore", "BypassProbeCore", "SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/StateCoreTests"
        ),
        .testTarget(
            name: "RoutingCoreTests",
            dependencies: ["RoutingCore", "StateCore", "SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/RoutingCoreTests"
        ),
        .testTarget(
            name: "LanCoreTests",
            dependencies: ["LanCore", "BypassProbeCore", "StateCore", "SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/LanCoreTests"
        ),
        .testTarget(
            name: "DiagnosticsCoreTests",
            dependencies: ["DiagnosticsCore", "SandboxCore", "LanCore", "NetWatchCore", "StateCore", "SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/DiagnosticsCoreTests"
        ),
        .testTarget(
            name: "ServerCoreTests",
            dependencies: ["ServerCore", "RoutingCore", "StateCore", "BypassProbeCore", "SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/ServerCoreTests"
        ),
        .testTarget(
            name: "LifecycleCoreTests",
            dependencies: ["LifecycleCore", "ServerCore", "RoutingCore", "StateCore", "BypassProbeCore", "SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/LifecycleCoreTests"
        ),
        .testTarget(
            name: "SandboxCoreTests",
            dependencies: ["SandboxCore", "LanCore", "StateCore", "SysNetCore", "CoreRuntime", "VPNGuardSchema"],
            path: "Tests/SandboxCoreTests"
        ),
        .testTarget(
            name: "ContractTests",
            dependencies: ["VPNGuardSchema", "CoreRuntime"],
            path: "Tests/ContractTests"
        )
    ]
)
