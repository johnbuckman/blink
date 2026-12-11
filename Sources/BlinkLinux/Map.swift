import Foundation

/// GPX tracks on an OpenStreetMap map. The Mac's snapshot uses Apple Maps; Linux uses the
/// OSM tiles the Mac app's own map view shows, with the attribution OSM requires.
enum Map {
    /// The tracks and routes, one list of (lat, lon) per segment.
    static func tracks(_ url: URL) -> [[(Double, Double)]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var segs: [[(Double, Double)]] = [], cur: [(Double, Double)] = []
        let scanner = text as NSString
        var i = 0
        let n = scanner.length
        // A small scan rather than XMLParser: only the tags and two attributes matter.
        while i < n {
            let r = scanner.range(of: "<", options: [], range: NSRange(location: i, length: n - i))
            guard r.location != NSNotFound else { break }
            let end = scanner.range(of: ">", options: [], range: NSRange(location: r.location, length: n - r.location))
            guard end.location != NSNotFound else { break }
            let tag = scanner.substring(with: NSRange(location: r.location + 1, length: end.location - r.location - 1))
            let name = tag.prefix { !$0.isWhitespace && $0 != "/" && $0 != ">" }.lowercased()
            let bare = name.split(separator: ":").last.map(String.init) ?? name
            if bare == "trkseg" || bare == "rte" || tag.hasPrefix("/trkseg") || tag.hasPrefix("/rte") || tag.hasSuffix(":trkseg") {
                if !cur.isEmpty { segs.append(cur); cur = [] }
            } else if bare == "trkpt" || bare == "rtept" {
                if let lat = attr(tag, "lat"), let lon = attr(tag, "lon") { cur.append((lat, lon)) }
            }
            i = end.location + 1
        }
        if !cur.isEmpty { segs.append(cur) }
        return segs
    }

    static func attr(_ tag: String, _ name: String) -> Double? {
        guard let r = tag.range(of: #"\b\#(name)\s*=\s*["']([-+0-9.eE]+)["']"#, options: .regularExpression) else { return nil }
        let m = String(tag[r])
        guard let q = m.firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
        return Double(m[m.index(after: q)...].dropLast())
    }

    /// Web Mercator, 0…1 across and down.
    static func project(_ lat: Double, _ lon: Double) -> (Double, Double) {
        let s = sin(max(min(lat, 85.05112878), -85.05112878) * .pi / 180)
        return ((lon + 180) / 360, 0.5 - log((1 + s) / (1 - s)) / (4 * .pi))
    }

    static let userAgent = "Blink/1.0 (personal file viewer, Linux; +https://github.com/johnbuckman/blink)"

    static func cacheDir() -> URL {
        let base = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
        return base.appendingPathComponent("com.decentespresso.blink/tiles/osm")
    }

    /// The tiles, from the cache (kept a week, as OSM's tile policy asks) or fetched over
    /// one connection (curl); missing ones are nil.
    static func tiles(_ wanted: [(Int, Int, Int)], timeout: Double) -> [String: Canvas] {
        let dir = cacheDir()
        var out: [String: Canvas] = [:], fetch: [(String, URL)] = []
        for (z, x, y) in wanted {
            let key = "\(z)/\(x)/\(y)"
            let file = dir.appendingPathComponent("\(key).png")
            let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow } ?? .infinity
            if age < 7 * 86400, let c = Pictures.stbLoad(file.path) { out[key] = c } else { fetch.append((key, file)) }
        }
        if !fetch.isEmpty, let curl = Tools.find("curl") {
            var args = ["-sS", "-f", "-L", "-A", userAgent, "--connect-timeout", "10", "--create-dirs"]
            for (key, file) in fetch {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                args += ["-o", file.path + ".part", "https://tile.openstreetmap.org/\(key).png"]
            }
            _ = Tools.run(curl, args, timeout: timeout, quiet: true)
            for (key, file) in fetch {
                let part = URL(fileURLWithPath: file.path + ".part")
                guard let c = Pictures.stbLoad(part.path) else { try? FileManager.default.removeItem(at: part); continue }
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.moveItem(at: part, to: file)
                out[key] = c
            }
        }
        return out
    }

    static func render(_ url: URL, _ o: Options) -> Result<Canvas, RenderFailure> {
        let segs = tracks(url).filter { !$0.isEmpty }
        guard !segs.isEmpty else { return .failure(.unreadable("has no track or route to show")) }
        let px = o.size(natural: nil), pt = o.points(px)
        let k = Double(px.0) / Double(pt.0)                 // pixels per point
        // The track's box, padded 8% of its larger side, grown to the picture's shape.
        let pts = segs.map { $0.map { project($0.0, $0.1) } }
        let all = pts.flatMap { $0 }
        var x0 = all.map(\.0).min()!, x1 = all.map(\.0).max()!, y0 = all.map(\.1).min()!, y1 = all.map(\.1).max()!
        var pad = max(x1 - x0, y1 - y0) * 0.08
        if pad == 0 { pad = 0.00005 }                         // a single point: about a street
        x0 -= pad; x1 += pad; y0 -= pad; y1 += pad
        let aspect = Double(pt.0) / Double(pt.1)
        if (x1 - x0) / (y1 - y0) < aspect {
            let w = (y1 - y0) * aspect, c = (x0 + x1) / 2; x0 = c - w / 2; x1 = c + w / 2
        } else {
            let h = (x1 - x0) / aspect, c = (y0 + y1) / 2; y0 = c - h / 2; y1 = c + h / 2
        }
        // Map scale: world width in points. Tiles from the finer zoom level once the map is
        // 30% of the way to it, so labels show at 62-123% of their size (OSM has no
        // high-resolution tiles; the Mac's Apple map has smaller labels than OSM's).
        let world = Double(pt.0) / (x1 - x0)
        let zf = log2(world / 256)
        let z = max(0, min(19, Int(floor(zf + 0.7))))
        let tilesAcross = Double(1 << z)
        let tx0 = Int(floor(x0 * tilesAcross)), tx1 = Int(floor(x1 * tilesAcross))
        let ty0 = max(0, Int(floor(y0 * tilesAcross))), ty1 = min(Int(tilesAcross) - 1, Int(floor(y1 * tilesAcross)))
        var wanted: [(Int, Int, Int)] = []
        if (tx1 - tx0 + 1) * (ty1 - ty0 + 1) <= 400 {
            for ty in ty0...max(ty0, ty1) { for tx in tx0...tx1 { wanted.append((z, ((tx % (1 << z)) + (1 << z)) % (1 << z), ty)) } }
        }
        Trace.mark("map set up")
        let got = tiles(wanted, timeout: o.timeout)
        Trace.mark("tiles")
        // The tiles side by side at their own size, then scaled to the picture.
        let mw = (tx1 - tx0 + 1) * 256, mh = (ty1 - ty0 + 1) * 256
        let mosaic = Canvas(width: mw, height: mh, fill: (0.949, 0.937, 0.914, 1))      // OSM's land colour
        for ty in ty0...max(ty0, ty1) {
            for tx in tx0...tx1 {
                let wx = ((tx % (1 << z)) + (1 << z)) % (1 << z)
                if let t = got["\(z)/\(wx)/\(ty)"] { mosaic.draw(t, x: (tx - tx0) * 256, y: (ty - ty0) * 256) }
            }
        }
        // The part of the mosaic the picture shows.
        let wpx = 256 * tilesAcross
        let cx = x0 * wpx - Double(tx0 * 256), cy = y0 * wpx - Double(ty0 * 256)
        let cw = (x1 - x0) * wpx, ch = (y1 - y0) * wpx
        let crop = Canvas(width: max(1, Int(cw.rounded())), height: max(1, Int(ch.rounded())), fill: (0.949, 0.937, 0.914, 1))
        let ox = Int(cx.rounded()), oy = Int(cy.rounded())
        for y in 0..<crop.height {
            let sy = y + oy
            guard sy >= 0, sy < mosaic.height else { continue }
            for x in 0..<crop.width {
                let sx = x + ox
                guard sx >= 0, sx < mosaic.width else { continue }
                let si = (sy * mosaic.width + sx) * 4, di = (y * crop.width + x) * 4
                crop.pixels[di] = mosaic.pixels[si]; crop.pixels[di + 1] = mosaic.pixels[si + 1]
                crop.pixels[di + 2] = mosaic.pixels[si + 2]; crop.pixels[di + 3] = 255
            }
        }
        let c = Pictures.resized(crop, px.0, px.1)
        // The track: 4 pt, round joins and ends, (0.9, 0.1, 0.35) at 90%, drawn once.
        let sx = Double(px.0) / (x1 - x0), sy = Double(px.1) / (y1 - y0)
        let lines = pts.map { $0.map { (($0.0 - x0) * sx, ($0.1 - y0) * sy) } }
        stroke(lines, width: 4 * k, on: c, colour: (0.9, 0.1, 0.35), alpha: 0.9)
        // The credit OSM asks for, as the Mac app's map shows it.
        let credit = "© OpenStreetMap contributors"
        let size = 10 * k
        let (tw, th) = c.measure(credit, size: size)
        let bx = Double(px.0) - 4 * k - tw - 4 * k, by = Double(px.1) - 4 * k - th - 2 * k
        c.rect(bx, by, tw + 4 * k, th + 2 * k, (0.925, 0.925, 0.925), alpha: 0.85)
        c.text(credit, x: bx + 2 * k, y: by + 1 * k, size: size, (0.15, 0.15, 0.15))
        if got.count < wanted.count {
            FileHandle.standardError.write(Data("blink render: \(url.path): \(wanted.count - got.count) of \(wanted.count) map tiles couldn't be fetched\n".utf8))
        }
        return .success(c)
    }

    /// Strokes polylines as one shape: each pixel's coverage is the most any segment gives
    /// it, so the joins aren't darker. Round joins and ends.
    static func stroke(_ lines: [[(Double, Double)]], width: Double, on c: Canvas, colour: (Float, Float, Float), alpha: Float) {
        var mask = [Float](repeating: 0, count: c.width * c.height)
        let r = width / 2
        for line in lines {
            let segs = line.count == 1 ? [(line[0], line[0])] : zip(line, line.dropFirst()).map { ($0, $1) }
            for (a, b) in segs {
                let minX = max(0, Int(floor(min(a.0, b.0) - r - 1))), maxX = min(c.width - 1, Int(ceil(max(a.0, b.0) + r + 1)))
                let minY = max(0, Int(floor(min(a.1, b.1) - r - 1))), maxY = min(c.height - 1, Int(ceil(max(a.1, b.1) + r + 1)))
                guard minX <= maxX, minY <= maxY else { continue }
                let dx = b.0 - a.0, dy = b.1 - a.1, len2 = dx * dx + dy * dy
                for y in minY...maxY {
                    for x in minX...maxX {
                        let px = Double(x) + 0.5, py = Double(y) + 0.5
                        let t = len2 > 0 ? max(0, min(1, ((px - a.0) * dx + (py - a.1) * dy) / len2)) : 0
                        let ex = px - (a.0 + t * dx), ey = py - (a.1 + t * dy)
                        let cov = Float(max(0, min(1, r + 0.5 - (ex * ex + ey * ey).squareRoot())))
                        let i = y * c.width + x
                        if cov > mask[i] { mask[i] = cov }
                    }
                }
            }
        }
        for i in 0..<mask.count where mask[i] > 0 { c.blend(i % c.width, i / c.width, colour, alpha * mask[i]) }
    }
}
