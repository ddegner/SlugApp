// swift-tools-version: 6.4
import PackageDescription
import Foundation

// SwiftPM and Xcode use the same release number, including source-only Linux builds.
let config = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Config/Version.xcconfig")
let settings = try String(contentsOf: config, encoding: .utf8)
guard let line = settings.split(separator: "\n").first(where: { $0.hasPrefix("CURRENT_PROJECT_VERSION = ") }),
      let build = Int32(line.dropFirst("CURRENT_PROJECT_VERSION = ".count)), build > 0 else {
    fatalError("Missing release build in Config/Version.xcconfig")
}

let package = Package(
    name: "SlugApp",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "slug-server", targets: ["SlugServer"]),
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
                .define("MAC_ENV", to: "1", .when(platforms: [.macOS])),
                .define("UNIX_ENV", to: "1", .when(platforms: [.linux])),
                .define("XMP_StaticBuild", to: "1"),
                .define("ENABLE_CPP_DOM_MODEL", to: "0"),
                .define("BanAllEntityUsage", to: "1"),
            ],
            linkerSettings: [.linkedLibrary("expat"), .linkedFramework("CoreFoundation", .when(platforms: [.macOS])), .linkedFramework("CoreServices", .when(platforms: [.macOS]))]
        ),
        .target(name: "FrameReviewMetadata", dependencies: ["CAdobeXMP"]),
        .target(name: "CSlugBuild", cSettings: [.define("SLUG_RELEASE_BUILD", to: String(build))]),
        .target(name: "SlugWire", dependencies: ["FrameReviewMetadata", "CSlugBuild"]),
        .target(name: "SlugWorker", dependencies: ["SlugWire", "FrameReviewMetadata", "CSlugPlatform"]),
        .executableTarget(name: "SlugServer", dependencies: ["SlugWorker", "SlugWire"]),
        .testTarget(name: "SlugWorkerTests", dependencies: ["SlugWorker", "SlugWire", "FrameReviewMetadata"]),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx17
)

#if os(Linux)
package.targets += [
        .systemLibrary(name: "CVips", pkgConfig: "vips", providers: [.apt(["libvips-dev"])]),
        .target(name: "CSlugPlatform", dependencies: [.target(name: "CVips", condition: .when(platforms: [.linux]))],
                linkerSettings: [.linkedLibrary("acl", .when(platforms: [.linux])),
                                 .linkedLibrary("crypto", .when(platforms: [.linux])),
                                 .linkedLibrary("raw", .when(platforms: [.linux]))]),
 ]
#else
package.products += [
        .library(name: "FrameReviewCore", targets: ["FrameReviewCore"]),
        .executable(name: "FrameReviewDevelopmentHost", targets: ["FrameReviewApp"]),
        .executable(name: "FrameReviewBenchmark", targets: ["FrameReviewBenchmark"]),
]
package.targets += [
        .target(name: "CSlugPlatform"),
        .target(name: "FrameReviewCore", dependencies: ["FrameReviewMetadata", "SlugWire"], resources: [.copy("Resources")], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "FrameReviewApp", dependencies: ["FrameReviewCore"]),
        .executableTarget(name: "FrameReviewBenchmark", dependencies: ["FrameReviewCore"]),
        .target(name: "SlugTestSupport", path: "Tests/SlugTestSupport"),
        .testTarget(name: "FrameReviewMetadataTests", dependencies: ["FrameReviewMetadata"]),
        .testTarget(name: "FrameReviewCoreTests", dependencies: ["SlugTestSupport", "FrameReviewCore", "FrameReviewMetadata"]),
        .testTarget(name: "FrameReviewAppTests", dependencies: ["SlugTestSupport", "FrameReviewApp", "FrameReviewCore", "SlugWorker"]),
]
#endif
