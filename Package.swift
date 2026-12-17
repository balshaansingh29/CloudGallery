// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CloudGallery",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "CloudGallery",
            path: "Sources/CloudGallery",
            resources: [
                .copy("Resources/SFaceEmbedder.mlmodelc")
            ]
        ),
        .testTarget(
            name: "CloudGalleryTests",
            dependencies: ["CloudGallery"],
            path: "Tests/CloudGalleryTests"
        )
    ]
)
