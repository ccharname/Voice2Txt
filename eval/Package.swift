// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "asr-eval",
    platforms: [
        // sherpa-onnx static lib was compiled for macOS 13.4; we use 14 to
        // suppress the "object file built for newer macOS" linker warnings.
        .macOS(.v14),
    ],
    products: [
        .executable(name: "asr-eval", targets: ["asr-eval"]),
        .library(name: "ASREvalCore", targets: ["ASREvalCore"]),
    ],
    dependencies: [
        // ArgumentParser for the CLI subcommands.
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
    ],
    targets: [
        // 1. Binary target: the prebuilt static library shipped with the app.
        //    Path is relative to Package.swift (eval/), pointing into the app tree.
        .binaryTarget(
            name: "SherpaOnnxBinary",
            path: "../Voice2Txt/SherpaOnnx/sherpa-onnx.xcframework"
        ),
        // 2. C shim — exposes the c-api.h headers as a Clang module that Swift can import.
        //    The xcframework alone doesn't carry a module.modulemap, so we ship one
        //    alongside a copy of c-api.h. Linking happens via SherpaOnnxBinary below.
        .target(
            name: "CSherpaOnnx",
            path: "Sources/CSherpaOnnx",
            sources: ["dummy.c"],
            publicHeadersPath: "include"
        ),
        // 3. Swift wrapper around the C API (1900-line helper from sherpa-onnx upstream).
        .target(
            name: "SherpaOnnx",
            dependencies: [
                "CSherpaOnnx",
                "SherpaOnnxBinary",
            ],
            path: "Sources/SherpaOnnx",
            linkerSettings: [
                // Sherpa-onnx static lib pulls in C++ runtime + Apple frameworks.
                .linkedLibrary("c++"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreML"),
                .linkedFramework("Foundation"),
            ]
        ),
        // 4. ASREvalCore — engines, metrics, reporter, corpus loader.
        .target(
            name: "ASREvalCore",
            dependencies: [
                "SherpaOnnx",
            ],
            path: "Sources/ASREvalCore"
        ),
        // 5. CLI executable.
        .executableTarget(
            name: "asr-eval",
            dependencies: [
                "ASREvalCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/asr-eval"
        ),
    ]
)
