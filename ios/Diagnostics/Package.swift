// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BoundedDiagnostics",
    platforms: [.iOS(.v16), .macOS(.v15)],
    products: [.library(name: "BoundedDiagnostics", targets: ["BoundedDiagnostics"])],
    targets: [
        .target(name: "BoundedDiagnostics", swiftSettings: [.treatAllWarnings(as: .error)]),
        .testTarget(name: "BoundedDiagnosticsTests", dependencies: ["BoundedDiagnostics"],
                    swiftSettings: [.treatAllWarnings(as: .error)]),
    ]
)
