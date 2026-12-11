import AppKit
import BlinkShared
import BlinkDocs
import BlinkSheets

/// One per window: shows a single file and knows how to zoom it.
protocol Viewer: AnyObject {
    var view: NSView { get }
    /// Natural content size in points, used to size the window before "fit".
    /// nil = no opinion (the window uses a sensible default).
    var preferredContentSize: NSSize? { get }
    var supportsZoom: Bool { get }
    func zoomIn()
    func zoomOut()
    func zoomToFit()
    func actualSize()
    /// Called once the view is in a window that has its final size.
    func didAppear()
    /// Called when the window closes: stop timers, players, file watchers.
    func tearDown()
    /// Pictures can be cropped to a rectangle drawn over them (see CropOverlay).
    var canCrop: Bool { get }
    var hasCropSelection: Bool { get }
    /// Saves the selection as a new file next to the original and returns it.
    func crop() throws -> URL?
    /// Arrows with labels drawn over a picture; saved into a copy of it.
    var arrowMode: Bool { get set }
    var boxMode: Bool { get set }
    var hasArrows: Bool { get }
    func saveWithArrows() throws -> URL?
    /// Video: its frames can be paused on and marked up with the picture tools.
    var canMarkUpFrames: Bool { get }
    func pauseAndGrabFrame() -> VideoFrame?
    func resumePlaying()
    func showControls(_ show: Bool)
    func togglePlay()
    var isPlaying: Bool { get }
    func step(by seconds: Double)
    /// Audio: save the stretch selected on the waveform as a clip.
    var canClip: Bool { get }
    var hasClipSelection: Bool { get }
    func saveClip(_ done: @escaping (URL?, NSError?) -> Void)
    /// `blink render`: an image of the file, with the view already laid out off screen
    /// at `canvas` pixels (see RenderCLI).
    func renderImage(_ request: any BlinkRenderRequest, canvas: NSSize, completion: @escaping (CGImage?) -> Void)
}

/// A still taken from a video: exactly when, and which frame.
struct VideoFrame {
    var image: CGImage
    var seconds: Double
    var frame: Int
    var frameRate: Double
}

extension Viewer {
    var preferredContentSize: NSSize? { nil }
    var supportsZoom: Bool { true }
    func didAppear() {}
    func tearDown() {}
    var canCrop: Bool { false }
    var hasCropSelection: Bool { false }
    func crop() throws -> URL? { nil }
    var arrowMode: Bool { get { false } set {} }
    var boxMode: Bool { get { false } set {} }
    var hasArrows: Bool { false }
    func saveWithArrows() throws -> URL? { nil }
    var canMarkUpFrames: Bool { false }
    func pauseAndGrabFrame() -> VideoFrame? { nil }
    func resumePlaying() {}
    func showControls(_ show: Bool) {}
    func togglePlay() {}
    var isPlaying: Bool { false }
    func step(by seconds: Double) {}
    var canClip: Bool { false }
    var hasClipSelection: Bool { false }
    func saveClip(_ done: @escaping (URL?, NSError?) -> Void) { done(nil, nil) }
    /// Views that draw the normal AppKit way (text, tables, Word documents).
    func renderImage(_ request: any BlinkRenderRequest, canvas: NSSize, completion: @escaping (CGImage?) -> Void) {
        completion(renderView(view, pixels: canvas))
    }
}

extension FileKind {
    @MainActor func makeViewer(_ url: URL) -> Viewer {
        switch self {
        case .image: return ImageViewer(url: url)
        case .csv: return CSVViewer(url: url)
        case .xlsx:
            // Our own reader gives a zoomable grid; Quick Look is the fallback for odd files.
            if let wb = XLSXWorkbook(url: url) { return CSVViewer(workbook: wb) }
            return PluginViewer.make("BlinkQuickLookViewer", url)
        case .word: return WordViewer(url: url)
        case .text: return TextViewer(url: url)
        case .pdf: return PluginViewer.make("BlinkPDFViewer", url)
        case .email: return PluginViewer.make("BlinkEmailViewer", url)
        case .spreadsheet: return PluginViewer.make("BlinkQuickLookViewer", url)
        case .gpx: return PluginViewer.make("BlinkGPXViewer", url)
        case .video: return PluginViewer.make("BlinkVideoViewer", url)
        case .audio: return PluginViewer.make("BlinkAudioViewer", url)
        case .markdown: return PluginViewer.make("BlinkMarkdownViewer", url)
        case .model: return PluginViewer.make("BlinkSTLViewer", url)
        }
    }
}

/// A viewer living in libBlinkViewers.dylib (see Package.swift for why it's separate).
final class PluginViewer: Viewer {
    private let plugin: BlinkPlugin

    private static let loaded: Bool = {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libBlinkViewers.dylib").path
        // Fallback for `swift run` / running the bare build product: the dylib sits next to the executable.
        let dev = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("libBlinkViewers.dylib").path
        let ok = dlopen(path, RTLD_NOW) != nil || dlopen(dev, RTLD_NOW) != nil
        LaunchTiming.mark("dylib loaded: \(ok)")
        return ok
    }()

    static func make(_ className: String, _ url: URL) -> Viewer {
        guard loaded, let cls = NSClassFromString(className) as? BlinkPlugin.Type else {
            return TextViewer(message: "Blink can't show this file: its viewer library is missing.")
        }
        return PluginViewer(plugin: cls.init(url: url))
    }

    private init(plugin: BlinkPlugin) { self.plugin = plugin }

    var view: NSView { plugin.view }
    var preferredContentSize: NSSize? { plugin.preferredSize == .zero ? nil : plugin.preferredSize }
    var supportsZoom: Bool { plugin.supportsZoom }
    func zoomIn() { plugin.zoomIn() }
    func zoomOut() { plugin.zoomOut() }
    func zoomToFit() { plugin.zoomToFit() }
    func actualSize() { plugin.actualSize() }
    func didAppear() { plugin.didAppear() }
    func tearDown() { plugin.tearDown() }
    func renderImage(_ request: any BlinkRenderRequest, canvas: NSSize, completion: @escaping (CGImage?) -> Void) {
        if let render = plugin.renderImage { render(request, completion) }
        else { completion(renderView(view, pixels: canvas)) }
    }
    var canMarkUpFrames: Bool { plugin.canMarkUpFrames ?? false }
    func pauseAndGrabFrame() -> VideoFrame? {
        guard let image = plugin.pauseAndGrabFrame?() else { return nil }
        return VideoFrame(image: image, seconds: plugin.grabbedSeconds ?? plugin.currentSeconds ?? 0,
                          frame: plugin.grabbedFrame ?? 0, frameRate: plugin.frameRate ?? 0)
    }
    func resumePlaying() { plugin.play?() }
    func showControls(_ show: Bool) { plugin.showControls?(show) }
    func togglePlay() { plugin.togglePlay?() }
    var isPlaying: Bool { plugin.isPlaying ?? false }
    func step(by seconds: Double) { plugin.step?(by: seconds) }
    var canClip: Bool { plugin.canClip ?? false }
    var hasClipSelection: Bool { plugin.hasClipSelection ?? false }
    func saveClip(_ done: @escaping (URL?, NSError?) -> Void) {
        guard let save = plugin.saveClip else { return done(nil, nil) }
        save(done)
    }
}
