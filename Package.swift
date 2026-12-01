// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuotaWatch",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "QuotaWatch",
            targets: ["QuotaWatch"]
        )
    ],
    targets: [
        .executableTarget(
            name: "QuotaWatch",
            path: "Sources/QuotaWatch"
        ),
        .testTarget(
            name: "QuotaWatchTests",
            dependencies: ["QuotaWatch"],
            path: "Tests/QuotaWatchTests"
        )
    ]
)
