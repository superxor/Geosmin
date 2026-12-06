// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DirectAudio",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DirectAudio", targets: ["DirectAudio"]),
        .executable(name: "directplay", targets: ["directplay"]),
    ],
    targets: [
        .target(
            name: "USBNative",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "CWavPack",
            exclude: ["LICENSE"],
            publicHeadersPath: "include",
            cSettings: [
                .define("ENABLE_DSD"),
                .define("HAVE___BUILTIN_CLZ"),
                .define("HAVE_FSEEKO"),
                .headerSearchPath("."),
            ]
        ),
        .target(
            name: "CSACD",
            publicHeadersPath: "include"
        ),
        .target(
            name: "DirectAudio",
            dependencies: ["USBNative", "CWavPack", "CSACD"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
        .executableTarget(
            name: "directplay",
            dependencies: ["DirectAudio"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
