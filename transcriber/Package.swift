// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "pandadive-transcribe",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "pandadive-transcribe", targets: ["pandadive-transcribe"])
    ],
    dependencies: [
        // traits: [] drops TTS, diarization and the NeMo text-normalization binary;
        // ASR does not need them and no resource bundle is produced.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6", traits: []),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.1.1"),
    ],
    targets: [
        .executableTarget(
            name: "pandadive-transcribe",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "WhisperKit"),
            ]
        )
    ]
)
