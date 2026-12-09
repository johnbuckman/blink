import AppKit

/// What `blink render` asks a viewer for: an image of the file, at a size given by
/// width and/or height in pixels. An ObjC protocol, like BlinkPlugin, so the executable
/// and the dylib share it by name (a class here would exist twice, once in each image).
@objc public protocol BlinkRenderRequest: NSObjectProtocol {
    /// Pixels; 0 = not given.
    var width: Int { get }
    var height: Int { get }
    /// Pixels per point the view is laid out at: 2 = text and controls at Retina size.
    var scale: CGFloat { get }
    /// PDF page, from 1.
    var page: Int { get }
    /// Video: seconds into it; negative = a tenth of the way through.
    var time: Double { get }
    /// STL: "fast", "shaded", "studio" or "photo"; nil = the look last chosen in the window.
    var look: String? { get }
    /// STL: degrees to turn the model about its vertical axis from the opening view (turntable videos).
    var angle: Double { get }
    /// Viewer-specific settings by name. STL: "material" (grey, clay, plastic, metal or
    /// #RRGGBB), "backdrop" (dark or light), "edges" ("1"), "samples" (Photo look).
    var options: [String: String] { get }
    /// How long to wait for slow content (web pages, maps, Quick Look), seconds.
    var timeout: Double { get }
}

public extension BlinkRenderRequest {
    /// The output size in pixels. Content with a natural size (a picture, a video frame,
    /// a PDF page) keeps its proportions: width alone or height alone sets the other,
    /// both give the largest size that fits inside. Content without one (a document,
    /// a map, a model) fills width × height, 4:3 when only one is given.
    func size(natural: NSSize?) -> NSSize {
        let w = CGFloat(width), h = CGFloat(height)
        if let n = natural, n.width > 0, n.height > 0 {
            switch (w > 0, h > 0) {
            case (true, true):
                let k = min(w / n.width, h / n.height)
                return NSSize(width: (n.width * k).rounded(), height: (n.height * k).rounded())
            case (true, false): return NSSize(width: w, height: (n.height * w / n.width).rounded())
            case (false, true): return NSSize(width: (n.width * h / n.height).rounded(), height: h)
            default: return n
            }
        }
        switch (w > 0, h > 0) {
        case (true, true): return NSSize(width: w, height: h)
        case (true, false): return NSSize(width: w, height: (w * 3 / 4).rounded())
        case (false, true): return NSSize(width: (h * 4 / 3).rounded(), height: h)
        default: return NSSize(width: 1600, height: 1200)
        }
    }

    /// The size in points to lay a view out at, for an image of `pixels`.
    func points(_ pixels: NSSize) -> NSSize {
        NSSize(width: (pixels.width / scale).rounded(), height: (pixels.height / scale).rounded())
    }
}

/// Draws a view (and everything in it that draws itself the normal AppKit way) into an
/// image of exactly `pixels`. Layer-only content — web pages, SceneKit, maps, video —
/// comes out blank; those viewers render themselves instead.
public func renderView(_ view: NSView, pixels: NSSize) -> CGImage? {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0,
          let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = bounds.size
    view.cacheDisplay(in: bounds, to: rep)
    return rep.cgImage
}

/// Scales (or draws) an image onto a canvas of exactly `pixels`, filling it.
public func resized(_ image: CGImage, to pixels: NSSize, background: CGColor? = nil) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    if let background { ctx.setFillColor(background); ctx.fill(CGRect(origin: .zero, size: pixels)) }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(origin: .zero, size: pixels))
    return ctx.makeImage()
}

/// Turns an NSImage (e.g. a web snapshot) into a CGImage of exactly `pixels`.
public func cgImage(_ image: NSImage, pixels: NSSize) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    image.draw(in: NSRect(origin: .zero, size: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()
}
