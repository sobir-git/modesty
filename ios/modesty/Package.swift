// swift-tools-version: 5.9

import PackageDescription

let package = Package(
  name: "modesty",
  platforms: [.iOS("13.0")],
  products: [.library(name: "modesty", targets: ["modesty"])],
  dependencies: [.package(name: "FlutterFramework", path: "../FlutterFramework")],
  targets: [
    .target(
      name: "modesty",
      dependencies: [.product(name: "FlutterFramework", package: "FlutterFramework")])
  ]
)
