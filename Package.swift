// swift-tools-version:6.2

import PackageDescription
import Foundation

extension Package.Dependency {
    enum LocalSearchPath {
        case package(path: String, isRelative: Bool, isEnabled: Bool)
    }

    static func package(local localSearchPaths: LocalSearchPath..., remote: Package.Dependency) -> Package.Dependency {
        let currentFilePath = #filePath
        let isClonedDependency = currentFilePath.contains("/checkouts/") ||
            currentFilePath.contains("/SourcePackages/") ||
            currentFilePath.contains("/.build/")

        if isClonedDependency {
            return remote
        }
        for local in localSearchPaths {
            switch local {
            case .package(let path, let isRelative, let isEnabled):
                guard isEnabled else { continue }
                let url = if isRelative {
                    URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: #filePath))
                } else {
                    URL(fileURLWithPath: path)
                }

                if FileManager.default.fileExists(atPath: url.path) {
                    return .package(path: url.path)
                }
            }
        }
        return remote
    }
}

let package = Package(
    name: "MusicPlayer",
    platforms: [
        .macOS(.v11),
    ],
    products: [
        .library(name: "MusicPlayer", targets: ["MusicPlayer"]),
        .library(name: "LXMusicPlayer", targets: ["LXMusicPlayer"]),
    ],
    dependencies: [
        .package(
            local: .package(
                path: "../mediaremote-adapter",
                isRelative: true,
                isEnabled: false
            ),
            remote: .package(
                url: "https://github.com/MxIris-LyricsX-Project/mediaremote-adapter",
                exact: "0.1.8"
            )
        ),
        
        .package(url: "https://github.com/Mx-Iris/FrameworkToolbox", from: "0.5.4"),
    ],
    targets: [
        .target(
            name: "MusicPlayer",
            dependencies: [
                .target(name: "LXMusicPlayer"),
                .target(name: "MediaRemotePrivate"),
                .product(name: "MediaRemoteAdapter", package: "mediaremote-adapter"),
                .product(name: "FoundationToolbox", package: "FrameworkToolbox"),
            ],
        ),
        .target(
            name: "LXMusicPlayer",
            cSettings: [
                .headerSearchPath("private"),
                .headerSearchPath("BridgingHeader"),
            ],
        ),
        .target(
            name: "MediaRemotePrivate",
        ),
        .testTarget(
            name: "LXMusicPlayerTests",
            dependencies: [
                .target(name: "LXMusicPlayer"),
            ],
            cSettings: [
                .headerSearchPath("../../Sources/LXMusicPlayer/Private"),
                .headerSearchPath("../../Sources/LXMusicPlayer/BridgingHeader"),
            ],
        ),
        .testTarget(
            name: "MusicPlayerTests",
            dependencies: [
                .target(name: "MusicPlayer"),
                .product(name: "MediaRemoteAdapter", package: "mediaremote-adapter"),
            ],
        ),
    ],
    swiftLanguageModes: [.v5],
)
