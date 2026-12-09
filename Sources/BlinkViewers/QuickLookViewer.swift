import AppKit
import Quartz
import QuickLookThumbnailing
import BlinkShared

/// Office documents (xlsx etc.) through the same renderer Finder's Quick Look uses.
/// Quick Look owns its own zoom, so the zoom controls are disabled for these.
@objc(BlinkQuickLookViewer) final class QuickLookViewer: NSObject, BlinkPlugin {
    private let preview: QLPreviewView
    private let url: URL

    var view: NSView { preview }
    var preferredSize: NSSize { NSSize(width: 1100, height: 800) }
    var supportsZoom: Bool { false }

    required init(url: URL) {
        self.url = url
        preview = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800), style: .normal)!
        super.init()
        preview.autostarts = true
        preview.previewItem = url as NSURL
    }

    func zoomIn() {}
    func zoomOut() {}
    func zoomToFit() {}
    func actualSize() {}

    func didAppear() {}
    func tearDown() { preview.close() }

    func renderImage(_ request: any BlinkRenderRequest, completion: @escaping (CGImage?) -> Void) {
        let px = request.size(natural: nil)
        let req = QLThumbnailGenerator.Request(fileAt: url, size: request.points(px), scale: request.scale,
                                               representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            DispatchQueue.main.async { completion(rep?.cgImage) }
        }
    }
}
