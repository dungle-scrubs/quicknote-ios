// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "QuicknoteProbeCore",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [.library(name: "Core", targets: ["Core"])],
    targets: [
        .target(
            name: "Core",
            swiftSettings: [.treatAllWarnings(as: .error)]
        ),
        .testTarget(
            name: "CoreTests",
            dependencies: ["Core"],
            swiftSettings: [.treatAllWarnings(as: .error)]
        ),
    ]
)
