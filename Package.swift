// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FrameReview",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "FrameReviewCore", targets: ["FrameReviewCore"]),
        .executable(name: "FrameReviewDevelopmentHost", targets: ["FrameReviewApp"]),
        .executable(name: "FrameReviewBenchmark", targets: ["FrameReviewBenchmark"]),
    ],
    targets: [
        .target(name: "FrameReviewCore", resources: [.copy("Resources")], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "FrameReviewApp", dependencies: ["FrameReviewCore"]),
        .executableTarget(name: "FrameReviewBenchmark", dependencies: ["FrameReviewCore"]),
        .testTarget(name: "FrameReviewCoreTests", dependencies: ["FrameReviewCore"]),
        .testTarget(name: "FrameReviewAppTests", dependencies: ["FrameReviewApp", "FrameReviewCore"]),
    ],
    swiftLanguageModes: [.v6]
)
