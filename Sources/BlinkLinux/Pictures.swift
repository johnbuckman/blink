import Foundation
import CBlinkRender

/// Pictures: read with stb (JPEG, PNG, GIF, BMP), anything else through ffmpeg; turned
/// upright as their EXIF says; scaled as the Mac scales them.
enum Pictures {
    /// The picture at full size, upright.
    static func load(_ url: URL) -> Canvas? {
        let ext = url.pathExtension.lowercased()
        var c: Canvas?
        if ["jpg", "jpeg", "png", "gif", "bmp"].contains(ext) || ext.isEmpty { c = stbLoad(url.path) }
        if c == nil, ["heic", "heif", "avif"].contains(ext) { c = tiled(url) }
        if c == nil, let ffmpeg = Tools.find("ffmpeg") {
            // One frame as PNG (the first, for animations), with any alpha.
            let png = Scratch.folder().appendingPathComponent("picture.png")
            if Tools.run(ffmpeg, ["-v", "error", "-y", "-i", url.path, "-frames:v", "1", "-pix_fmt", "rgba", png.path]) {
                c = stbLoad(png.path)
            }
        }
        guard let c else { return nil }
        if ["jpg", "jpeg"].contains(ext) || ext.isEmpty, let o = jpegOrientation(url), o > 1 { return oriented(c, o) }
        return c
    }

    /// A HEIF picture stored as a grid of tiles (as iPhones save them): ffmpeg reads the
    /// tiles as separate streams, so they are put together here as ffprobe lays them out.
    static func tiled(_ url: URL) -> Canvas? {
        guard let probe = Tools.find("ffprobe"), let ffmpeg = Tools.find("ffmpeg"),
              let out = Tools.output(probe, ["-v", "error", "-show_stream_groups", "-of", "json", url.path]),
              let json = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let groups = json["stream_groups"] as? [[String: Any]],
              let grid = groups.first(where: { ($0["type"] as? String) == "Tile Grid" }),
              let comp = (grid["components"] as? [[String: Any]])?.first,
              let tiles = comp["subcomponents"] as? [[String: Any]], !tiles.isEmpty else { return nil }
        func int(_ d: [String: Any], _ k: String) -> Int { (d[k] as? Int) ?? Int((d[k] as? String) ?? "") ?? 0 }
        let cw = int(comp, "coded_width"), ch = int(comp, "coded_height")
        let w = int(comp, "width"), h = int(comp, "height")
        let ox = int(comp, "horizontal_offset"), oy = int(comp, "vertical_offset")
        guard cw > 0, ch > 0, w > 0, h > 0 else { return nil }
        let dir = Scratch.folder()
        var args = ["-v", "error", "-y", "-i", url.path]
        for (i, t) in tiles.enumerated() {
            args += ["-map", "0:\(int(t, "stream_index"))", "-frames:v", "1", "-update", "1", "-pix_fmt", "rgba",
                     dir.appendingPathComponent("t\(i).png").path]
        }
        guard Tools.run(ffmpeg, args) else { return nil }
        let whole = Canvas(width: w, height: h)
        for (i, t) in tiles.enumerated() {
            guard let tile = stbLoad(dir.appendingPathComponent("t\(i).png").path) else { return nil }
            let tx = int(t, "tile_horizontal_offset") - ox, ty = int(t, "tile_vertical_offset") - oy
            for y in 0..<tile.height where ty + y >= 0 && ty + y < h {
                for x in 0..<tile.width where tx + x >= 0 && tx + x < w {
                    let si = (y * tile.width + x) * 4, di = ((ty + y) * w + tx + x) * 4
                    for k in 0..<4 { whole.pixels[di + k] = tile.pixels[si + k] }
                }
            }
        }
        return whole
    }

    static func stbLoad(_ path: String) -> Canvas? {
        var w: Int32 = 0, h: Int32 = 0, n: Int32 = 0
        guard let px = stbi_load(path, &w, &h, &n, 4) else { return nil }
        defer { stbi_image_free(px) }
        return Canvas(width: Int(w), height: Int(h), pixels: Array(UnsafeBufferPointer(start: px, count: Int(w * h * 4))))
    }

    /// A copy at exactly w x h.
    static func resized(_ c: Canvas, _ w: Int, _ h: Int) -> Canvas {
        if w == c.width && h == c.height { return c }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        br_resize_rgba8(c.pixels, Int32(c.width), Int32(c.height), &out, Int32(w), Int32(h))
        return Canvas(width: w, height: h, pixels: out)
    }

    /// The EXIF orientation of a JPEG (1 = upright … 8), if it has one.
    static func jpegOrientation(_ url: URL) -> Int? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let b = [UInt8]((try? fh.read(upToCount: 128 * 1024)) ?? Data())
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var i = 2
        while i + 4 <= b.count, b[i] == 0xFF {
            let marker = b[i + 1]
            let len = Int(b[i + 2]) << 8 | Int(b[i + 3])
            if marker == 0xDA || len < 2 { break }
            if marker == 0xE1, i + 10 < b.count, Array(b[(i + 4)..<(i + 10)]) == Array("Exif\0\0".utf8) {
                let t = i + 10
                guard t + 8 < b.count else { return nil }
                let le = b[t] == 0x49
                func u16(_ o: Int) -> Int { o + 1 < b.count ? (le ? Int(b[o]) | Int(b[o + 1]) << 8 : Int(b[o]) << 8 | Int(b[o + 1])) : 0 }
                func u32(_ o: Int) -> Int { u16(le ? o : o + 2) | u16(le ? o + 2 : o) << 16 }
                let ifd = t + u32(t + 4)
                let n = u16(ifd)
                for k in 0..<n {
                    let e = ifd + 2 + k * 12
                    if u16(e) == 0x0112 { return u16(e + 8) }
                }
                return nil
            }
            i += 2 + len
        }
        return nil
    }

    /// Turns a picture as EXIF orientation o says (2-8).
    static func oriented(_ c: Canvas, _ o: Int) -> Canvas {
        let swap = o >= 5
        let w = swap ? c.height : c.width, h = swap ? c.width : c.height
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                // Where (x, y) of the upright picture comes from in the stored one.
                let (sx, sy): (Int, Int)
                switch o {
                case 2: (sx, sy) = (c.width - 1 - x, y)
                case 3: (sx, sy) = (c.width - 1 - x, c.height - 1 - y)
                case 4: (sx, sy) = (x, c.height - 1 - y)
                case 5: (sx, sy) = (y, x)
                case 6: (sx, sy) = (y, c.height - 1 - x)
                case 7: (sx, sy) = (c.width - 1 - y, c.height - 1 - x)
                case 8: (sx, sy) = (c.width - 1 - y, x)
                default: (sx, sy) = (x, y)
                }
                let si = (sy * c.width + sx) * 4, di = (y * w + x) * 4
                out[di] = c.pixels[si]; out[di + 1] = c.pixels[si + 1]; out[di + 2] = c.pixels[si + 2]; out[di + 3] = c.pixels[si + 3]
            }
        }
        return Canvas(width: w, height: h, pixels: out)
    }
}

extension Canvas {
    /// A filled rectangle (pixels), blended.
    /// Edge pixels get the share of them it covers.
    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: (Float, Float, Float), alpha: Float = 1) {
        guard w > 0, h > 0 else { return }
        let x0 = max(0, Int(floor(x))), x1 = min(width, Int(ceil(x + w)))
        let y0 = max(0, Int(floor(y))), y1 = min(height, Int(ceil(y + h)))
        guard x0 < x1, y0 < y1 else { return }
        for py in y0..<y1 {
            let cy = min(Double(py + 1), y + h) - max(Double(py), y)
            for px in x0..<x1 {
                let cx = min(Double(px + 1), x + w) - max(Double(px), x)
                blend(px, py, c, alpha * Float(cx * cy))
            }
        }
    }
}
