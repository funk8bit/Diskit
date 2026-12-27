// swift-tools-version: 6.0

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .unsafeFlags(["-strict-concurrency=complete"]),
]

var products: [Product] = [
    .library(name: "DiskitLocalization", targets: ["DiskitLocalization"]),
    .library(name: "DiskitScanner", targets: ["DiskitScanner"]),
    .library(name: "DiskitProductCore", targets: ["DiskitProductCore"]),
    .executable(name: "diskit-staleness-benchmark", targets: ["DiskitStalenessBenchmark"]),
]

var targets: [Target] = [
    .target(name: "DiskitLocalization", swiftSettings: strictSettings),
    .target(name: "DiskitProductCore", dependencies: ["DiskitScanner", "DiskitLocalization"], swiftSettings: strictSettings),
    .target(name: "DiskitFrontendCore", dependencies: ["DiskitScanner", "DiskitProductCore", "DiskitLocalization"], swiftSettings: strictSettings),
    .testTarget(name: "DiskitFrontendCoreTests", dependencies: ["DiskitFrontendCore", "DiskitScanner", "DiskitProductCore"], swiftSettings: strictSettings),
    .target(name: "CDiskitProduct"),
    .testTarget(name: "DiskitProductCoreTests", dependencies: ["DiskitProductCore", "DiskitLocalization"], swiftSettings: strictSettings),
    .target(
        name: "DiskitScanner",
        dependencies: ["DiskitLocalization"],
        swiftSettings: strictSettings
    ),
    .testTarget(
        name: "DiskitScannerTests",
        dependencies: ["DiskitScanner", "DiskitLocalization"],
        swiftSettings: strictSettings
    ),
    .executableTarget(
        name: "DiskitStalenessBenchmark",
        dependencies: ["DiskitScanner"],
        swiftSettings: strictSettings
    ),
]

#if os(Linux) || os(Windows)
targets.append(.target(
    name: "DiskitCommandCore",
    dependencies: ["DiskitScanner", "DiskitLocalization"],
    swiftSettings: strictSettings
))
targets.append(.testTarget(
    name: "DiskitCommandCoreTests",
    dependencies: ["DiskitCommandCore"],
    swiftSettings: strictSettings
))
#endif

#if os(macOS)
products.append(.library(name: "DiskitMacAdapter", targets: ["DiskitMacAdapter"]))
targets.append(.target(
    name: "DiskitMacAdapter",
    dependencies: ["DiskitScanner", "DiskitLocalization"],
    swiftSettings: strictSettings
))
products.append(.executable(name: "diskit-mac-profile", targets: ["DiskitMacProfiler"]))
targets.append(.executableTarget(
    name: "DiskitMacProfiler",
    dependencies: ["DiskitScanner", "DiskitMacAdapter"],
    swiftSettings: strictSettings
))
targets.append(.testTarget(
    name: "DiskitMacAdapterTests",
    dependencies: ["DiskitMacAdapter"],
    swiftSettings: strictSettings
))
#elseif os(Linux)
products.append(.library(name: "DiskitLinuxAdapter", targets: ["DiskitLinuxAdapter"]))
products.append(.executable(name: "diskit-linux", targets: ["DiskitLinuxCLI"]))
products.append(.executable(
    name: "diskit-linux-profile",
    targets: ["DiskitLinuxProfiler"]
))
products.append(.library(
    name: "DiskitFrontendBridge",
    type: .static,
    targets: ["DiskitFrontendBridge"]
))
targets.append(.target(
    name: "CDiskitLinux"
))
targets.append(.target(
    name: "DiskitLinuxAdapter",
    dependencies: ["DiskitScanner", "DiskitProductCore", "DiskitLocalization", "CDiskitLinux"],
    swiftSettings: strictSettings
))
targets.append(.target(
    name: "DiskitLinuxCommand",
    dependencies: ["DiskitCommandCore", "DiskitScanner", "DiskitLinuxAdapter"],
    swiftSettings: strictSettings
))
targets.append(.target(
    name: "DiskitFrontendBridge",
    dependencies: ["DiskitFrontendCore", "DiskitLocalization", "DiskitScanner", "DiskitProductCore", "CDiskitProduct", "DiskitLinuxAdapter"],
    swiftSettings: strictSettings
))
targets.append(.executableTarget(
    name: "DiskitLinuxCLI",
    dependencies: ["DiskitLinuxCommand"],
    swiftSettings: strictSettings
))
targets.append(.executableTarget(
    name: "DiskitLinuxProfiler",
    dependencies: ["DiskitScanner", "DiskitLinuxAdapter"],
    swiftSettings: strictSettings
))
targets.append(.testTarget(
    name: "DiskitLinuxAdapterTests",
    dependencies: ["DiskitLinuxAdapter"],
    swiftSettings: strictSettings
))
targets.append(.testTarget(
    name: "DiskitLinuxCommandTests",
    dependencies: ["DiskitLinuxCommand"],
    swiftSettings: strictSettings
))
#elseif os(Windows)
products.append(.library(
    name: "DiskitWindowsAdapter",
    targets: ["DiskitWindowsAdapter"]
))
products.append(.library(
    name: "DiskitWindowsMFT",
    targets: ["DiskitWindowsMFT"]
))
products.append(.library(
    name: "DiskitWindowsMFTAdapter",
    targets: ["DiskitWindowsMFTAdapter"]
))
products.append(.executable(
    name: "diskit-windows-mft-inventory",
    targets: ["DiskitWindowsMFTInventory"]
))
products.append(.executable(
    name: "diskit-windows",
    targets: ["DiskitWindowsCLI"]
))
products.append(.executable(
    name: "diskit-windows-profile",
    targets: ["DiskitWindowsProfiler"]
))
products.append(.library(
    name: "DiskitFrontendBridge",
    type: .dynamic,
    targets: ["DiskitFrontendBridge"]
))
targets.append(.target(
    name: "CDiskitWindows",
    linkerSettings: [.linkedLibrary("cfgmgr32"), .linkedLibrary("ole32"), .linkedLibrary("shell32"),
                     .linkedLibrary("uuid"), .linkedLibrary("ntdll")]
))
targets.append(.target(
    name: "DiskitWindowsAdapter",
    dependencies: ["DiskitScanner", "DiskitProductCore", "DiskitLocalization", "CDiskitWindows"],
    swiftSettings: strictSettings,
    linkerSettings: [.linkedLibrary("ntdll")]
))
targets.append(.testTarget(
    name: "DiskitWindowsAdapterTests",
    dependencies: [
        "DiskitWindowsAdapter",
        "DiskitWindowsMFTComparison",
        "DiskitProductCore",
        "CDiskitWindows",
    ],
    swiftSettings: strictSettings
))
targets.append(.target(
    name: "DiskitWindowsMFT",
    swiftSettings: strictSettings
))
targets.append(.testTarget(
    name: "DiskitWindowsMFTTests",
    dependencies: ["DiskitWindowsMFT"],
    swiftSettings: strictSettings
))
targets.append(.target(
    name: "DiskitWindowsMFTAdapter",
    dependencies: ["DiskitScanner", "DiskitWindowsMFT"],
    swiftSettings: strictSettings
))
targets.append(.target(
    name: "DiskitWindowsMFTComparison",
    dependencies: [
        "DiskitScanner",
        "DiskitWindowsAdapter",
        "DiskitWindowsMFT",
        "DiskitWindowsMFTAdapter",
    ],
    swiftSettings: strictSettings
))
targets.append(.testTarget(
    name: "DiskitWindowsMFTAdapterTests",
    dependencies: [
        "DiskitScanner",
        "DiskitWindowsMFT",
        "DiskitWindowsMFTAdapter",
    ],
    swiftSettings: strictSettings
))
targets.append(.testTarget(
    name: "DiskitWindowsMFTComparisonTests",
    dependencies: [
        "DiskitScanner",
        "DiskitWindowsMFTComparison",
    ],
    swiftSettings: strictSettings
))
// The tools that take a scan root embed a long-path-aware manifest.
let longPathAwareTool: [LinkerSetting] = [
    .unsafeFlags([
        "-Xlinker", "/MANIFEST:EMBED",
        "-Xlinker", "/MANIFESTINPUT:\(Context.packageDirectory)/Windows/LongPathAware.manifest",
    ]),
]
targets.append(.executableTarget(
    name: "DiskitWindowsMFTInventory",
    dependencies: [
        "DiskitWindowsMFT",
        "DiskitWindowsMFTComparison",
    ],
    swiftSettings: strictSettings,
    linkerSettings: longPathAwareTool
))
targets.append(.target(
    name: "DiskitWindowsCommand",
    dependencies: ["DiskitCommandCore", "DiskitScanner", "DiskitWindowsAdapter"],
    swiftSettings: strictSettings
))
targets.append(.target(
    name: "DiskitFrontendBridge",
    dependencies: ["DiskitFrontendCore", "DiskitLocalization",
        "DiskitProductCore", "CDiskitProduct",
        "DiskitScanner",
        "DiskitWindowsAdapter",
        "DiskitWindowsMFT",
        "DiskitWindowsMFTAdapter",
    ],
    swiftSettings: strictSettings
))
targets.append(.executableTarget(
    name: "DiskitWindowsCLI",
    dependencies: ["DiskitWindowsCommand"],
    swiftSettings: strictSettings,
    linkerSettings: longPathAwareTool
))
targets.append(.executableTarget(
    name: "DiskitWindowsProfiler",
    dependencies: ["DiskitScanner", "DiskitWindowsAdapter"],
    swiftSettings: strictSettings,
    linkerSettings: longPathAwareTool
))
targets.append(.testTarget(
    name: "DiskitWindowsCommandTests",
    dependencies: ["DiskitWindowsCommand"],
    swiftSettings: strictSettings
))
#endif

#if os(Linux) || os(Windows)
targets.append(.target(
    name: "CFrontendBridgeTestSupport",
    dependencies: ["CDiskitProduct"],
    path: "Tests/CFrontendBridgeTestSupport"
))
#if os(Windows)
// The expected MFT start messages are the Windows adapter's.
let bridgeTestPlatformDependencies: [Target.Dependency] = ["DiskitWindowsAdapter"]
#else
let bridgeTestPlatformDependencies: [Target.Dependency] = []
#endif
targets.append(.testTarget(
    name: "DiskitFrontendBridgeTests",
    dependencies: ["DiskitFrontendBridge", "DiskitFrontendCore", "DiskitScanner",
                   "CFrontendBridgeTestSupport"] + bridgeTestPlatformDependencies,
    swiftSettings: strictSettings
))
#endif

let package = Package(
    name: "DiskitKit",
    platforms: [
        .macOS(.v14),
    ],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v6]
)
