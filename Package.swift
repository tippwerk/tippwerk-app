// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TippwerkCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "KeyboardEngine", targets: ["KeyboardEngine"]),
        .library(name: "LatinCore", targets: ["LatinCore"]),
    ],
    targets: [
        // Upstream AOSP LatinIME C++ core (Apache 2.0, via symlink into vendor/aosp-latinime) + our C bridge.
        .target(
            name: "LatinCore",
            path: "Sources/LatinCore",
            exclude: ["upstream/dictionary/structure/backward/v402/Readme.txt"],
            sources: ["bridge", "upstream/dictionary", "upstream/suggest", "upstream/utils"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("shim"),
                .headerSearchPath("upstream"),
                .headerSearchPath("shim/srcroot"),
                .define("NDEBUG"),
                .unsafeFlags(["-O3"]),
            ],
            linkerSettings: [.linkedLibrary("icucore")]
        ),
        // Prebuilt upstream llama.cpp (MIT, ggml-org/llama.cpp releases).
        .binaryTarget(name: "llama", path: "vendor-bin/llama.xcframework"),
        // Direct C++ bridge over llama.cpp (MIT) for context scoring & next-word prediction.
        .target(
            name: "LatinLM",
            dependencies: ["llama"],
            path: "Sources/LatinLM",
            sources: ["bridge"],
            publicHeadersPath: "include",
            cxxSettings: [
                .define("NDEBUG"),
                .unsafeFlags(["-O3"]),
            ],
            linkerSettings: [.linkedFramework("Accelerate")]
        ),
        // macOS-only LM benchmark CLI: `swift run -c release lmtest <model.gguf>`.
        .executableTarget(
            name: "lmtest",
            dependencies: ["LatinLM", "KeyboardEngine"],
            path: "Sources/lmtest"
        ),
        // Platform-neutral keyboard engine (suggestions, autocorrect, SHARK2 swipe decoder, input logic).
        .target(
            name: "KeyboardEngine",
            dependencies: ["LatinCore", "LatinLM"],
            path: "Sources/KeyboardEngine",
            linkerSettings: [.linkedFramework("Accelerate")]
        ),
        .testTarget(
            name: "KeyboardEngineTests",
            dependencies: ["KeyboardEngine"],
            path: "Tests/KeyboardEngineTests"
        ),
    ],
    cxxLanguageStandard: .cxx17
)
