import Foundation
import CBlinkRender

/// An 8-bit RGBA picture (straight alpha, sRGB, top row first) with just the drawing the
/// dimensions and the view sheet need: anti-aliased polygons, lines and text.
final class Canvas {
    let width: Int, height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, fill: (Float, Float, Float, Float) = (0, 0, 0, 0)) {
        self.width = width; self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        let f = [fill.0, fill.1, fill.2, fill.3].map { UInt8(max(0, min(1, $0)) * 255 + 0.5) }
        for i in 0..<(width * height) { pixels[i * 4] = f[0]; pixels[i * 4 + 1] = f[1]; pixels[i * 4 + 2] = f[2]; pixels[i * 4 + 3] = f[3] }
    }

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width; self.height = height; self.pixels = pixels
    }

    /// Blends colour c (sRGB 0-1, alpha a) over pixel (x, y), as Core Graphics does (in sRGB).
    @inline(__always) func blend(_ x: Int, _ y: Int, _ c: (Float, Float, Float), _ a: Float) {
        guard x >= 0, y >= 0, x < width, y < height, a > 0 else { return }
        let i = (y * width + x) * 4
        let da = Float(pixels[i + 3]) / 255
        let oa = a + da * (1 - a)
        guard oa > 0 else { return }
        for (k, v) in [c.0, c.1, c.2].enumerated() {
            let d = Float(pixels[i + k]) / 255
            let o = (v * a + d * da * (1 - a)) / oa
            pixels[i + k] = UInt8(max(0, min(1, o)) * 255 + 0.5)
        }
        pixels[i + 3] = UInt8(max(0, min(1, oa)) * 255 + 0.5)
    }

    /// Paints another canvas at (x, y), over what's there.
    func draw(_ other: Canvas, x: Int, y: Int) {
        for yy in 0..<other.height {
            for xx in 0..<other.width {
                let i = (yy * other.width + xx) * 4
                let a = Float(other.pixels[i + 3]) / 255
                guard a > 0 else { continue }
                blend(x + xx, y + yy, (Float(other.pixels[i]) / 255, Float(other.pixels[i + 1]) / 255, Float(other.pixels[i + 2]) / 255), a)
            }
        }
    }

    /// A filled polygon, 4×4 samples per pixel at its edges.
    func fill(_ pts: [(Double, Double)], _ c: (Float, Float, Float), alpha: Float = 1) {
        guard pts.count >= 3 else { return }
        let minX = max(0, Int(floor(pts.map(\.0).min()!))), maxX = min(width - 1, Int(ceil(pts.map(\.0).max()!)))
        let minY = max(0, Int(floor(pts.map(\.1).min()!))), maxY = min(height - 1, Int(ceil(pts.map(\.1).max()!)))
        guard minX <= maxX, minY <= maxY else { return }
        func inside(_ x: Double, _ y: Double) -> Bool {     // even-odd
            var c = false
            var j = pts.count - 1
            for i in 0..<pts.count {
                let (xi, yi) = pts[i], (xj, yj) = pts[j]
                if (yi > y) != (yj > y), x < (xj - xi) * (y - yi) / (yj - yi) + xi { c.toggle() }
                j = i
            }
            return c
        }
        for y in minY...maxY {
            for x in minX...maxX {
                var n = 0
                for sy in 0..<4 { for sx in 0..<4 where inside(Double(x) + (Double(sx) + 0.5) / 4, Double(y) + (Double(sy) + 0.5) / 4) { n += 1 } }
                if n > 0 { blend(x, y, c, alpha * Float(n) / 16) }
            }
        }
    }

    /// A straight line `width` pixels wide, square ends.
    func line(_ a: (Double, Double), _ b: (Double, Double), width w: Double, _ c: (Float, Float, Float), alpha: Float = 1) {
        let dx = b.0 - a.0, dy = b.1 - a.1, l = hypot(dx, dy)
        guard l > 0 else { return }
        let nx = -dy / l * w / 2, ny = dx / l * w / 2
        fill([(a.0 + nx, a.1 + ny), (b.0 + nx, b.1 + ny), (b.0 - nx, b.1 - ny), (a.0 - nx, a.1 - ny)], c, alpha: alpha)
    }

    // MARK: Text

    /// Text size: width, and the line height (ascent + descent), in pixels.
    func measure(_ text: String, size: Double) -> (Double, Double) {
        guard let font = Font.shared else { return (Double(text.count) * size * 0.55, size * 1.2) }
        return font.measure(text, size: size)
    }

    /// Draws text with the top left of its line box at (x, y).
    func text(_ text: String, x: Double, y: Double, size: Double, _ c: (Float, Float, Float)) {
        Font.shared?.draw(text, on: self, x: x, y: y, size: size, colour: c)
    }
}

/// The font for labels: Inter SemiBold (the Mac uses its system font, semibold).
final class Font {
    private var info = stbtt_fontinfo()
    /// The font file, at a fixed address: stb keeps a pointer into it. Never freed (one font, for the run).
    private let data: UnsafeMutablePointer<UInt8>
    private let ascent: Int32, descent: Int32

    static let shared: Font? = Resources.url("fonts/Inter-SemiBold.ttf").flatMap { Font(url: $0) }
        ?? ["/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf"]
            .lazy.compactMap { Font(url: URL(fileURLWithPath: $0)) }.first

    init?(url: URL) {
        guard let d = try? Data(contentsOf: url), !d.isEmpty else { return nil }
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
        d.copyBytes(to: buf, count: d.count)
        var fi = stbtt_fontinfo()
        guard stbtt_InitFont(&fi, buf, 0) != 0 else { buf.deallocate(); return nil }
        var a: Int32 = 0, de: Int32 = 0, g: Int32 = 0
        stbtt_GetFontVMetrics(&fi, &a, &de, &g)
        data = buf; info = fi; ascent = a; descent = de
    }

    private func with<T>(_ body: (inout stbtt_fontinfo) -> T) -> T { body(&info) }

    func measure(_ text: String, size: Double) -> (Double, Double) {
        with { info in
            let scale = stbtt_ScaleForMappingEmToPixels(&info, Float(size))
            var w: Float = 0
            let scalars = Array(text.unicodeScalars)
            for (i, ch) in scalars.enumerated() {
                var adv: Int32 = 0, lsb: Int32 = 0
                stbtt_GetCodepointHMetrics(&info, Int32(ch.value), &adv, &lsb)
                w += Float(adv) * scale
                if i + 1 < scalars.count { w += Float(stbtt_GetCodepointKernAdvance(&info, Int32(ch.value), Int32(scalars[i + 1].value))) * scale }
            }
            return (Double(w), Double(Float(ascent - descent) * scale))
        }
    }

    func draw(_ text: String, on canvas: Canvas, x: Double, y: Double, size: Double, colour: (Float, Float, Float)) {
        with { info in
            let scale = stbtt_ScaleForMappingEmToPixels(&info, Float(size))
            let baseline = y + Double(Float(ascent) * scale)
            var pen = x
            let scalars = Array(text.unicodeScalars)
            for (i, ch) in scalars.enumerated() {
                let cp = Int32(ch.value)
                var adv: Int32 = 0, lsb: Int32 = 0
                stbtt_GetCodepointHMetrics(&info, cp, &adv, &lsb)
                let sx = Float(pen - floor(pen))
                var x0: Int32 = 0, y0: Int32 = 0, x1: Int32 = 0, y1: Int32 = 0
                stbtt_GetCodepointBitmapBoxSubpixel(&info, cp, scale, scale, sx, 0, &x0, &y0, &x1, &y1)
                let gw = Int(x1 - x0), gh = Int(y1 - y0)
                if gw > 0, gh > 0 {
                    var bmp = [UInt8](repeating: 0, count: gw * gh)
                    bmp.withUnsafeMutableBufferPointer { b in
                        stbtt_MakeCodepointBitmapSubpixel(&info, b.baseAddress, Int32(gw), Int32(gh), Int32(gw), scale, scale, sx, 0, cp)
                    }
                    let ox = Int(floor(pen)) + Int(x0), oy = Int(baseline.rounded()) + Int(y0)
                    for yy in 0..<gh { for xx in 0..<gw where bmp[yy * gw + xx] > 0 {
                        canvas.blend(ox + xx, oy + yy, colour, Float(bmp[yy * gw + xx]) / 255)
                    } }
                }
                pen += Double(Float(adv) * scale)
                if i + 1 < scalars.count { pen += Double(Float(stbtt_GetCodepointKernAdvance(&info, cp, Int32(scalars[i + 1].value))) * scale) }
            }
        }
    }
}
