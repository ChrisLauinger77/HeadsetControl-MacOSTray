// swift-tools-version:6.1
import PackageDescription

let package = Package(
    name: "HeadsetControl-MacOSTray",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .systemLibrary(
            name: "HeadsetControlCLib",
            path: "HeadsetControlCLib"
        ),
        .executableTarget(
            name: "HeadsetControl-MacOSTray",
            dependencies: ["HeadsetControlCLib"],
            path: "HeadsetControl-MacOSTray",
            exclude: ["BuildNumber.xcconfig"],
            resources: [
                .copy("Assets.xcassets"),
                .copy("HIDAPI-LICENSE.txt")
            ]
        ),
        .testTarget(
            name: "HeadsetControl-MacOSTrayTests",
            dependencies: ["HeadsetControl-MacOSTray"],
            path: "HeadsetControl-MacOSTrayTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
