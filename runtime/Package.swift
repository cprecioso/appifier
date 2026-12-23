// swift-tools-version: 6.2
import PackageDescription

let containerization: [Target.Dependency] = [
    .product(name: "Containerization", package: "containerization"),
    .product(name: "ContainerizationEXT4", package: "containerization"),
    .product(name: "ContainerizationExtras", package: "containerization"),
    .product(name: "ContainerizationOCI", package: "containerization"),
]

let package = Package(
    name: "AppifierRuntime",
    platforms: [.macOS("26.0")],
    products: [.library(name: "AppifierRuntime", targets: ["AppifierRuntime"])],
    dependencies: [
        // Pre-1.0 and breaking between minor versions, so pinned exactly.
        // Keep `InitImageTag` in internal/images/images.go in step with it.
        .package(url: "https://github.com/apple/containerization.git", exact: "0.61.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"),
    ],
    targets: [
        // The app. The project of each app only passes in its configuration.
        .target(name: "AppifierRuntime", dependencies: ["AppifierCore"], swiftSettings: [.defaultIsolation(MainActor.self)]),
        // Everything except the user interface: document, images, virtual machine, proxy.
        .target(
            name: "AppifierCore",
            dependencies: containerization + [
                .product(name: "CryptoExtras", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
        // Build-time tool: writes the formatted, empty disk image that new documents start from.
        .executableTarget(
            name: "AppifierMakeDisk",
            dependencies: [.product(name: "ContainerizationEXT4", package: "containerization")]
        ),
        // Build-time tool: draws the logo for the icon.
        .executableTarget(name: "AppifierDrawLogo"),
        .testTarget(name: "AppifierCoreTests", dependencies: ["AppifierCore"]),
    ]
)
