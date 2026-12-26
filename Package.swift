// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "SlugApp",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "FrameReviewCore", targets: ["FrameReviewCore"]),
        .executable(name: "FrameReviewDevelopmentHost", targets: ["FrameReviewApp"]),
        .executable(name: "FrameReviewBenchmark", targets: ["FrameReviewBenchmark"]),
    ],
    targets: [
        .target(
            name: "CAdobeXMP",
            path: "ThirdParty/AdobeXMPCore",
            exclude: [
                "LICENSE", "ORIGIN.md", "build", "public", "XMPCore/source/CoreObjectFactoryImpl.cpp",
                "source/SafeStringAPIs.cpp", "source/UnicodeInlines.incl_cpp",
            ],
            sources: [
                "FrameAdobeXMP.cpp",
                "XMPCore/source",
                "source",
                "third-party/zuid/interfaces/MD5.cpp",
            ],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("."),
                .headerSearchPath("public/include"),
                .define("MAC_ENV", to: "1"),
                .define("XMP_StaticBuild", to: "1"),
                .define("ENABLE_CPP_DOM_MODEL", to: "0"),
                .define("BanAllEntityUsage", to: "1"),
            ],
            linkerSettings: [.linkedLibrary("expat"), .linkedFramework("CoreFoundation"), .linkedFramework("CoreServices")]
        ),
        .target(name: "FrameReviewMetadata", dependencies: ["CAdobeXMP"]),
        .target(name: "FrameReviewCore", dependencies: ["FrameReviewMetadata"], resources: [.copy("Resources")], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "FrameReviewApp", dependencies: ["FrameReviewCore"]),
        .executableTarget(name: "FrameReviewBenchmark", dependencies: ["FrameReviewCore"]),
        .target(name: "SlugTestSupport", path: "Tests/SlugTestSupport"),
        .testTarget(name: "FrameReviewMetadataTests", dependencies: ["FrameReviewMetadata"]),
        .testTarget(name: "FrameReviewCoreTests", dependencies: ["SlugTestSupport", "FrameReviewCore", "FrameReviewMetadata"]),
        .testTarget(name: "FrameReviewAppTests", dependencies: ["SlugTestSupport", "FrameReviewApp", "FrameReviewCore"]),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx17
)
