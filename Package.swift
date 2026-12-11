// swift-tools-version:5.9
import PackageDescription

// Two images, for launch speed: the Blink executable links only AppKit and ImageIO
// (images, text, CSV). Everything that pulls in a heavy framework — PDFKit, WebKit,
// MapKit, AVKit, Quick Look — lives in libBlinkViewers.dylib, which is dlopen'ed the
// first time such a file is opened.
let package = Package(
    name: "Blink",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Blink", targets: ["Blink"]),
        .library(name: "BlinkViewers", type: .dynamic, targets: ["BlinkViewers"]),
        // `blink render` for Linux (and any machine): 3D models on the CPU. Built as one
        // static binary by tools/linux/build.sh; it also builds and runs on the Mac.
        .executable(name: "blink-linux", targets: ["BlinkLinux"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-cmark.git", branch: "gfm"),
    ],
    targets: [
        .target(name: "BlinkShared", path: "Sources/BlinkShared"),
        // 3D model readers and the 3D looks' settings: plain Swift, shared by the Mac
        // viewer and the Linux renderer (blink-linux).
        .target(name: "BlinkModel", path: "Sources/BlinkModel"),
        .executableTarget(
            name: "Blink",
            dependencies: ["BlinkShared"],
            path: "Sources/Blink"
        ),
        .target(
            name: "CBlinkRender",
            path: "Sources/CBlinkRender",
            cSettings: [.unsafeFlags(["-O3", "-fno-math-errno", "-Wno-unused-function"])]
        ),
        .executableTarget(
            name: "BlinkLinux",
            dependencies: ["BlinkModel", "CBlinkRender"],
            path: "Sources/BlinkLinux"
        ),
        .target(
            name: "BlinkViewers",
            dependencies: [
                "BlinkShared",
                "BlinkModel",
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
            ],
            path: "Sources/BlinkViewers"
        ),
    ]
)
