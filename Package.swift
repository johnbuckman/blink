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
        // `blink render` for Linux (and any machine): 3D models on the CPU, other files
        // through Linux tools. Built as one static binary by tools/linux/build.sh; it also
        // builds and runs on the Mac.
        .executable(name: "blink-linux", targets: ["BlinkLinux"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-cmark.git", branch: "gfm"),
    ],
    targets: [
        // Readers with no Apple frameworks, shared by the Mac viewers and blink render on
        // Linux: file kinds, CSV, email (MIME) and the HTML pages built from them.
        .target(name: "BlinkDocs", path: "Sources/BlinkDocs"),
        // .xlsx sheets. Its own target because its XML parser delegates are NSObjects:
        // linked into both Mac images they would clash, so only the app (and Linux) link it.
        .target(name: "BlinkSheets", path: "Sources/BlinkSheets"),
        // Markdown to HTML (cmark-gfm).
        .target(
            name: "BlinkMarkdown",
            dependencies: [
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
            ],
            path: "Sources/BlinkMarkdown"
        ),
        .target(name: "BlinkShared", dependencies: ["BlinkDocs"], path: "Sources/BlinkShared"),
        // 3D model readers and the 3D looks' settings: plain Swift, shared by the Mac
        // viewer and the Linux renderer (blink-linux).
        .target(name: "BlinkModel", path: "Sources/BlinkModel"),
        .executableTarget(
            name: "Blink",
            dependencies: ["BlinkShared", "BlinkDocs", "BlinkSheets"],
            path: "Sources/Blink"
        ),
        .target(
            name: "CBlinkRender",
            path: "Sources/CBlinkRender",
            cSettings: [.unsafeFlags(["-O3", "-fno-math-errno", "-Wno-unused-function"])]
        ),
        .executableTarget(
            name: "BlinkLinux",
            dependencies: ["BlinkModel", "CBlinkRender", "BlinkDocs", "BlinkSheets", "BlinkMarkdown"],
            path: "Sources/BlinkLinux"
        ),
        .target(
            name: "BlinkViewers",
            dependencies: [
                "BlinkShared",
                "BlinkModel",
                "BlinkDocs",
                "BlinkMarkdown",
            ],
            path: "Sources/BlinkViewers"
        ),
    ]
)
