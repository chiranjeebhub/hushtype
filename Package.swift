// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Hushtype",
    // SpeechAnalyzer, the on-device transcriber, ships with macOS 26 and iOS 26. HushtypeCore is
    // shared with the iPhone and iPad keyboard (chiranjeebhub/hushtype-keyboard).
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .executable(name: "Hushtype", targets: ["Hushtype"]),
        .library(name: "HushtypeCore", targets: ["HushtypeCore"]),
    ],
    dependencies: [
        // Auto-updates for builds distributed outside the App Store.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.0"),
        // Parakeet speech-to-text on the Neural Engine (0.18.5 adds the streaming English model). Only
        // speech recognition is used, so text-to-speech, diarization and the NeMo normalizer are left out.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.5", traits: []),
    ],
    targets: [
        // Pure pipeline logic: on-device speech-to-text and Claude cleanup. No AppKit.
        .target(name: "HushtypeCore"),
        // The menu bar app: hotkey, recording, overlay, text insertion, settings.
        .executableTarget(
            name: "Hushtype",
            dependencies: [
                "HushtypeCore",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            // The app bundle carries Sparkle.framework in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "HushtypeCoreTests",
            dependencies: ["HushtypeCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
