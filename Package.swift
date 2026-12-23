// swift-tools-version:5.9
// Only for `swift test`: compiles the platform-independent logic of the app. The app itself is built by Xcode.
import PackageDescription

let package = Package(
    name: "QuillLogic",
    targets: [
        .target(name: "QuillLogic", path: "Quill/Logic"),
        .testTarget(name: "QuillLogicTests", dependencies: ["QuillLogic"], path: "Tests"),
    ]
)
