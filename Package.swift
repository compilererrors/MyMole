// swift-tools-version:6.2
import PackageDescription

// MyMole — a native SwiftUI Mac cleaner. Everything runs on MyMole's own
// engine. In the direct edition, system-level work goes through a privileged
// tool for one request at a time, via an approved service or an administrator
// prompt. The App Store edition has no such tool.
let package = Package(
    name: "MyMole",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "MyMole", targets: ["MyMole"]),
        .library(name: "StorageKit", targets: ["StorageKit"]),
        .library(name: "SystemKit", targets: ["SystemKit"]),
        .library(name: "PrivilegedKit", targets: ["PrivilegedKit"]),
        .executable(name: "MyMoleHelper", targets: ["MyMoleHelper"]),
    ],
    targets: [
        .target(name: "StorageCore", path: "Sources/StorageKit/Core"),
        .target(name: "StorageAppRules", dependencies: ["StorageCore"], path: "Sources/StorageKit/Apps"),
        .target(name: "StorageCleanup", dependencies: ["StorageCore", "StorageAppRules"], path: "Sources/StorageKit/Clean"),
        .target(name: "StorageProjects", dependencies: ["StorageCore"], path: "Sources/StorageKit/Projects"),
        .target(name: "StorageDuplicates", dependencies: ["StorageCore"], path: "Sources/StorageKit/Duplicates"),
        .target(
            name: "StorageKit",
            dependencies: ["StorageCore", "StorageAppRules", "StorageCleanup", "StorageProjects", "StorageDuplicates"],
            path: "Sources/StorageKit/Facade"
        ),
        // Live readings of the Mac itself: CPU, memory, volumes, disk and
        // network throughput, battery and the busiest processes.
        .target(
            name: "SystemKit",
            path: "Sources/SystemKit"
        ),
        // What runs as root, and the contract with it: maintenance tasks,
        // system cache rules, and the request and reply the tool reads and
        // prints (versioned JSON on its command line/output or authenticated XPC).
        .target(
            name: "PrivilegedKit",
            dependencies: ["StorageCore", "StorageAppRules"],
            path: "Sources/PrivilegedKit"
        ),
        // The privileged tool: handles approved requests under a shared lock,
        // as an on-demand service or a one-shot command.
        .executableTarget(
            name: "MyMoleHelper",
            dependencies: ["PrivilegedKit"],
            path: "Sources/MyMoleHelper"
        ),
        .target(name: "MyMoleDesign", dependencies: ["StorageCore"], path: "Sources/MyMole/Design"),
        .executableTarget(
            name: "MyMole",
            dependencies: ["StorageKit", "SystemKit", "PrivilegedKit", "MyMoleDesign"],
            path: "Sources/MyMole",
            exclude: ["Design"]
        ),
        .target(name: "TestSupport", path: "Tests/TestSupport"),
        .testTarget(
            name: "MyMoleTests",
            dependencies: [
                "MyMole", "MyMoleDesign", "PrivilegedKit", "SystemKit",
                "StorageKit", "StorageCore", "StorageAppRules", "StorageCleanup", "StorageProjects", "StorageDuplicates",
                "TestSupport",
            ],
            path: "Tests/MyMoleTests"
        ),
        .testTarget(
            name: "StorageKitTests",
            dependencies: [
                "StorageKit", "StorageCore", "StorageAppRules", "StorageCleanup", "StorageProjects", "StorageDuplicates",
                "TestSupport",
            ],
            path: "Tests/StorageKitTests",
            resources: [.copy("Fixtures/UninstallCorpus.json"), .copy("Fixtures/Receipts.json")]
        ),
        .testTarget(
            name: "PrivilegedKitTests",
            dependencies: ["PrivilegedKit", "StorageKit"],
            path: "Tests/PrivilegedKitTests"
        ),
        .testTarget(
            name: "SystemKitTests",
            dependencies: ["SystemKit"],
            path: "Tests/SystemKitTests"
        ),
    ]
)
