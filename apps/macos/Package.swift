// swift-tools-version: 6.0
import PackageDescription
import Foundation

#if arch(arm64)
let codecArchitecture = "arm64"
#else
let codecArchitecture = "x86_64"
#endif

let vpxPrefix = ([ProcessInfo.processInfo.environment["OPENUU_LIBVPX_PREFIX"]].compactMap { $0 }
    + ["/opt/homebrew/opt/libvpx", "/usr/local/opt/libvpx"]).first {
    FileManager.default.fileExists(atPath: "\($0)/include/vpx/vpx_encoder.h")
        && FileManager.default.fileExists(atPath: "\($0)/lib/libvpx.a")
}

let aomPrefix = ([ProcessInfo.processInfo.environment["OPENUU_LIBAOM_PREFIX"]].compactMap { $0 }
    + [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("build/libaom-3.13.1-macos-\(codecArchitecture)").path]).first {
    FileManager.default.fileExists(atPath: "\($0)/include/aom/aom_encoder.h")
        && FileManager.default.fileExists(atPath: "\($0)/lib/libaom.a")
}

var codecCSettings: [CSetting] = []
var codecLinkerSettings: [LinkerSetting] = []
if let vpxPrefix {
    codecCSettings.append(.define("OPENUU_HAS_VPX"))
    codecCSettings.append(.unsafeFlags(["-I\(vpxPrefix)/include"]))
    codecLinkerSettings.append(.unsafeFlags(["\(vpxPrefix)/lib/libvpx.a"]))
}
if let aomPrefix {
    codecCSettings.append(.define("OPENUU_HAS_AOM"))
    codecCSettings.append(.unsafeFlags(["-I\(aomPrefix)/include"]))
    codecLinkerSettings.append(.unsafeFlags(["\(aomPrefix)/lib/libaom.a"]))
    codecLinkerSettings.append(.linkedLibrary("c++"))
}

let package = Package(
    name: "OpenUUMacOS",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "OpenUUApp", targets: ["OpenUUApp"])
    ],
    targets: [
        .systemLibrary(
            name: "COpenUUCore",
            path: "Sources/COpenUUCore"
        ),
        .target(
            name: "COpenUUVPX",
            cSettings: codecCSettings,
            linkerSettings: codecLinkerSettings
        ),
        .executableTarget(
            name: "OpenUUApp",
            dependencies: ["COpenUUCore", "COpenUUVPX"],
            path: "Sources/OpenUUApp",
            linkerSettings: [
                .unsafeFlags(["-L../../target/release", "-lopenuu_core"]),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("IOKit"),
            ]
        ),
        .testTarget(
            name: "OpenUUAppTests",
            dependencies: ["OpenUUApp"],
            path: "Tests/OpenUUAppTests"
        )
    ]
)
