// swift-tools-version: 6.0
// WyomingKit — implémentation Swift native du protocole Wyoming (Home Assistant).
// Aucune dépendance externe : Foundation uniquement, plus Network.framework sur macOS.

import PackageDescription

let package = Package(
    name: "WyomingKit",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .library(name: "WyomingKit", targets: ["WyomingKit"])
    ],
    targets: [
        .target(
            name: "WyomingKit",
            path: "Sources/WyomingKit"
        ),
        // Outil de développement : serveur Wyoming POSIX avec moteurs de test
        // (sinusoïde / compteur d'octets). Sert aux tests d'interopérabilité
        // avec la bibliothèque Python « wyoming ». Il n'est pas embarqué dans l'app.
        .executableTarget(
            name: "wyoming-dev-server",
            dependencies: ["WyomingKit"],
            path: "Sources/wyoming-dev-server"
        ),
        .testTarget(
            name: "WyomingKitTests",
            dependencies: ["WyomingKit"],
            path: "Tests/WyomingKitTests"
        ),
    ]
)
