// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "ProjectShelf",
  platforms: [.macOS(.v14)],
  products: [.executable(name: "ProjectShelf", targets: ["ProjectShelf"])],
  targets: [
    .executableTarget(name: "ProjectShelf"),
    .testTarget(name: "ProjectShelfTests", dependencies: ["ProjectShelf"]),
  ]
)
