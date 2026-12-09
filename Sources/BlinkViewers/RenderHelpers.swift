import AppKit
import WebKit
import BlinkShared

/// Calls `ready` once the page has finished loading (plus a moment for layout and
/// images), or after `timeout` seconds, whichever comes first.
@MainActor func whenLoaded(_ web: WKWebView, timeout: Double, _ ready: @escaping () -> Void) {
    let deadline = Date().addingTimeInterval(timeout)
    func check() {
        if (!web.isLoading && web.estimatedProgress >= 1) || Date() > deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { ready() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
        }
    }
    check()
}

/// Draws `container` into an image of `pixels`, with every web view inside it filled in
/// from its own snapshot (web content doesn't draw through cacheDisplay).
@MainActor func renderWithWebViews(_ container: NSView, pixels: NSSize, completion: @escaping (CGImage?) -> Void) {
    guard let base = renderView(container, pixels: pixels) else { return completion(nil) }
    var webs: [WKWebView] = []
    func collect(_ v: NSView) {
        if let w = v as? WKWebView, !w.isHidden, w.bounds.width > 0 { webs.append(w); return }
        v.subviews.forEach(collect)
    }
    collect(container)
    let k = pixels.width / max(container.bounds.width, 1)
    guard let ctx = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return completion(nil) }
    ctx.setFillColor(.white)
    ctx.fill(CGRect(origin: .zero, size: pixels))
    ctx.draw(base, in: CGRect(origin: .zero, size: pixels))

    var pending = webs
    func next() {
        guard let web = pending.popLast() else { return completion(ctx.makeImage()) }
        let config = WKSnapshotConfiguration()
        config.rect = web.bounds
        config.snapshotWidth = NSNumber(value: Double(web.bounds.width * k))
        web.takeSnapshot(with: config) { image, _ in
            if let image {
                var r = web.convert(web.bounds, to: container)
                if container.isFlipped { r.origin.y = container.bounds.height - r.maxY }
                let dest = CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k)
                ctx.setFillColor(.white)
                ctx.fill(dest)
                if let cg = cgImage(image, pixels: dest.size) { ctx.draw(cg, in: dest) }
            }
            next()
        }
    }
    next()
}
