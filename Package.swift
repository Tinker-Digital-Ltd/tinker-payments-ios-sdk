// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TinkerPayments",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "TinkerPayments", targets: ["TinkerPayments"])
    ],
    targets: [
        .target(
            name: "TinkerPayments",
            resources: [.process("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "TinkerPaymentsTests",
            dependencies: ["TinkerPayments"],
            resources: [.copy("Fixtures")]
        )
    ]
)
