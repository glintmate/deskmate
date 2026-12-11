// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Soket",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Soket", targets: ["Soket"]),
    ],
    targets: [
        // 纯逻辑：坐标换算、标注模型、快捷键描述、HTTP-over-UDS 客户端等（无 AppKit 依赖）
        .target(
            name: "SoketCore",
            path: "Sources/SoketCore"
        ),
        .executableTarget(
            name: "Soket",
            dependencies: ["SoketCore"],
            path: "Sources/Soket"
        ),
        .testTarget(
            name: "SoketCoreTests",
            dependencies: ["SoketCore"],
            path: "Tests/SoketCoreTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
