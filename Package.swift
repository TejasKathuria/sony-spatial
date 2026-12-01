// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DolbyEnabler",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "DolbyEnabler", targets: ["DolbyEnabler"])
    ],
    targets: [
        .executableTarget(
            name: "DolbyEnabler",
            path: "Sources/DolbyEnabler",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFAudio"),
                .linkedFramework("CoreBluetooth")
            ]
        )
    ]
)
