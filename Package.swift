// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SocketPortManager",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SocketPortManager",
            path: "Sources/SocketPortManager"
        )
    ]
)
