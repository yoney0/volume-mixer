// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VolumeMixerCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "VolumeMixerCore", targets: ["VolumeMixerCore"]),
        // MCP 서버 실행 파일이 쓴다. Foundation만 쓰므로 오디오 코드가 함께 들어가지 않는다.
        .library(name: "MixerControl", targets: ["MixerControl"]),
    ],
    targets: [
        .target(name: "CGainProcessor"),
        .target(name: "MixerControl"),
        .target(name: "VolumeMixerCore", dependencies: ["CGainProcessor", "MixerControl"]),
        .testTarget(
            name: "VolumeMixerCoreTests",
            dependencies: ["VolumeMixerCore", "CGainProcessor", "MixerControl"]
        ),
    ]
)
