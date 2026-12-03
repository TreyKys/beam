// swift-tools-version:5.9
import PackageDescription

// BeamCore contains all the platform-independent logic of Beam (HTTP parsing,
// streaming ZIP writing, CRC32, file naming/planning and the manifest model).
// It has no Apple-only dependencies so it can be unit-tested on Linux and macOS.
let package = Package(
    name: "BeamCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "BeamCore", targets: ["BeamCore"]),
    ],
    targets: [
        .target(name: "BeamCore"),
        .testTarget(name: "BeamCoreTests", dependencies: ["BeamCore"]),
    ],
    swiftLanguageVersions: [.v5]
)
