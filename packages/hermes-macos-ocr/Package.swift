// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "HermesMacOSOCR",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "PaladinOCR", targets: ["PaladinOCR"]),
        .executable(name: "OCRSmokeTool", targets: ["OCRSmokeTool"]),
        .executable(name: "OCRCoreSelfTests", targets: ["OCRCoreSelfTests"])
    ],
    targets: [
        .target(
            name: "OCRCore",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "PaladinOCR",
            dependencies: ["OCRCore"]
        ),
        .executableTarget(
            name: "OCRSmokeTool",
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "OCRCoreSelfTests",
            dependencies: ["OCRCore"],
            path: "Tests/OCRCoreSelfTests"
        )
    ]
)
