// swift-tools-version: 6.2
import Foundation
import PackageDescription

let cltFrameworksPath = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
let cltUsrLibPath = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
let hasCLTTestingFramework = FileManager.default.fileExists(
    atPath: "\(cltFrameworksPath)/Testing.framework"
)

let testSwiftSettings: [SwiftSetting] = hasCLTTestingFramework
    ? [.unsafeFlags(["-F", cltFrameworksPath])]
    : []

let testLinkerSettings: [LinkerSetting] = hasCLTTestingFramework
    ? [.unsafeFlags([
        "-F", cltFrameworksPath,
        "-Xlinker", "-rpath", "-Xlinker", cltFrameworksPath,
        "-Xlinker", "-rpath", "-Xlinker", cltUsrLibPath
    ])]
    : []

let package = Package(
    name: "Furlr",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "FurlrCore",
            targets: ["FurlrCore"]
        ),
        .executable(
            name: "Furlr",
            targets: ["Furlr"]
        )
    ],
    targets: [
        .target(
            name: "FurlrCore",
            path: "Sources/Furlr",
            exclude: [
                "Resources/Info.plist",
                "Resources/AppIcon.icns"
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreText"),
                .linkedFramework("ImageIO"),
                .linkedFramework("PDFKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Translation"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "Furlr",
            dependencies: ["FurlrCore"],
            path: "Sources/FurlrAppEntry"
        ),
        .testTarget(
            name: "FurlrTests",
            dependencies: ["FurlrCore"],
            path: "Tests/FurlrTests",
            swiftSettings: testSwiftSettings,
            linkerSettings: testLinkerSettings
        )
    ]
)
