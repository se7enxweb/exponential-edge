// swift-tools-version:6.0
// SPDX-License-Identifier: GPL-2.0-or-later

import PackageDescription

let package = Package(
    name: "exponential-edge",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "exp-edge", targets: ["ExpEdge"]),
        .library(name: "EdgeKit", targets: ["EdgeKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", from: "4.110.1"),
        .package(url: "https://github.com/vapor/leaf.git", from: "4.4.0"),
        .package(url: "https://github.com/vapor/leaf-kit.git", from: "1.12.0"),
        .package(url: "https://github.com/vapor/redis.git", from: "4.11.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0" ..< "5.0.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
        .package(url: "https://github.com/se7enxweb/exponentialcms-client-swift.git", from: "0.0.2"),
    ],
    targets: [
        .target(
            name: "EdgeKit",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Leaf", package: "leaf"),
                .product(name: "LeafKit", package: "leaf-kit"),
                .product(name: "Redis", package: "redis"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "ExponentialClient", package: "exponentialcms-client-swift"),
            ]
        ),
        .executableTarget(
            name: "ExpEdge",
            dependencies: [
                "EdgeKit",
                .product(name: "Vapor", package: "vapor"),
            ]
        ),
        .testTarget(
            name: "EdgeKitTests",
            dependencies: [
                "EdgeKit",
                .product(name: "XCTVapor", package: "vapor"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ExponentialClient", package: "exponentialcms-client-swift"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
