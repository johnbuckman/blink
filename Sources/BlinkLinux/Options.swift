import Foundation

/// The command line of `blink render`, as the Mac's RenderCLI takes it (same options, same
/// messages), for the files this build renders.
struct Options {
    static let usage = """
    usage: blink render FILE... [options]

    Turns a file into a picture: images, PDF, video, audio (waveform), 3D models (STL,
    3MF, STEP, OBJ), GPX tracks (map), Markdown, email, Word, Excel/CSV, text, and
    Office/iWork files. This is the Linux build: it uses ffmpeg, poppler (pdftocairo),
    Chromium and LibreOffice for some of them (see the README).

      -o, --output PATH     output file (one input only)
      -d, --outdir DIR      folder for the outputs (default: next to each input)
      -w, --width PX        width in pixels
      -h, --height PX       height in pixels
                            Pictures, video frames and PDF pages keep their shape: give
                            one side, or both for the largest size that fits inside.
                            Other files fill width x height (4:3 if only one is given).
                            Default: the natural size, or 1600 x 1200.
      -f, --format FMT      png (default), jpg, avif, tiff, gif, bmp; or taken from
                            --output's extension
      -q, --quality Q       0-1 for jpg/avif (default 0.9)
          --scale S         pixels per point for text and controls (default 2 = Retina)
          --page N          PDF, and presentations and other Office files: page, from 1
                            (default 1)
          --time S          video: seconds in (default: a tenth of the way through)
          --look L          3D: fast, shaded, studio or photo (ray traced); default: fast
          --material M      3D: grey, clay, plastic, rubber, metal, anodised, glass, resin,
                            a colour as #RRGGBB (--colour #RRGGBB tints anodised), or file:
                            the colours and pictures in an OBJ file (its default when it has them)
          --backdrop B      3D: dark or light (a pale studio floor with no horizon)
          --lighting L      3D: studio, window, overcast or sunset
          --view V          3D: iso (three-quarter, default), front, back, left, right, top
          --ortho           3D: flat, orthographic view (no perspective)
          --up y|z          3D: which axis is up (Z for STL and 3MF; Y for most OBJ, and for
                            STEP from Fusion 360 or SolidWorks)
          --views           3D: a sheet of front, top, right and three-quarter views with
                            dimensions and the overall size
          --dimensions      3D: width, depth and height drawn on the picture
          --section S       3D: cut away half the model across x, y or z to show inside
          --transparent     3D: just the model and its shadow, on transparency (png, tiff, avif)
          --floor F         3D: matte (default) or glossy (a soft reflection)
          --dof             3D photo look: depth of field, focused on the model
          --edges           3D: thin lines on sharp edges (not in the photo look)
          --samples N       3D photo look: rays per pixel (default 384; more = smoother, slower)
          --denoise on|off  3D photo look: smooth leftover grain (default on)
          --spin            3D: a turntable video of the model turning once, as mp4 (default),
                            mov or gif
          --seconds S       --spin: length (default 6)
          --fps N           --spin: frames per second (default 30)
          --timeout S       wait this long for web pages, maps and Office files; 3D photo
                            look: stop adding samples after this long (default 20)
          --help

    Without -o, FILE.ext becomes FILE.ext.png (so it never overwrites the original).
    Prints each picture's path; exits 1 if any file failed.

    examples:
      blink render part.stl --look photo --material clay --backdrop light -w 2000
      blink render part.stl --spin --look studio -w 1280 -o part.mp4
      blink render part.stl --views --look studio --backdrop light -w 2400
      blink render report.pdf --page 3 -w 1200 -f jpg
      blink render clip.mov --time 12.5 -o frame.png
      blink render *.md -d previews -w 1000
    """

    var inputs: [URL] = []
    var output: URL?
    var outdir: URL?
    var format = ""
    var quality = 0.9
    var width = 0
    var height = 0
    var look: String?
    var options: [String: String] = [:]
    var spin = false
    var seconds = 6.0
    var fps = 30.0
    var timeout = 20.0
    var scale = 2.0
    var page = 1
    var time = -1.0

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("blink render: \(message)\n".utf8))
        exit(2)
    }

    static let formats = ["png", "jpg", "avif", "tiff", "gif", "bmp"]

    init(_ args: [String]) {
        var i = 0
        func value(_ name: String) -> String {
            i += 1
            guard i < args.count else { Self.fail("\(name) needs a value") }
            return args[i]
        }
        func number(_ name: String) -> Double {
            let v = value(name)
            guard let d = Double(v), d >= 0 else { Self.fail("\(name): '\(v)' isn't a number") }
            return d
        }
        func path(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--help": print(Self.usage); exit(0)
            case "-o", "--output": output = path(value(a))
            case "-d", "--outdir": outdir = URL(fileURLWithPath: (value(a) as NSString).expandingTildeInPath, isDirectory: true)
            case "-w", "--width": width = Int(number(a))
            case "-h", "--height": height = Int(number(a))
            case "-f", "--format": format = value(a).lowercased()
            case "-q", "--quality": quality = min(number(a), 1)
            case "--scale": scale = max(number(a), 0.25)
            case "--page": page = max(Int(number(a)), 1)
            case "--time": time = number(a)
            case "--look":
                let l = value(a).lowercased()
                guard ["fast", "shaded", "studio", "photo"].contains(l) else { Self.fail("--look: fast, shaded, studio or photo") }
                look = l
            case "--material": options["material"] = value(a)
            case "--backdrop":
                let b = value(a).lowercased()
                guard ["dark", "light"].contains(b) else { Self.fail("--backdrop: dark or light") }
                options["backdrop"] = b
            case "--edges": options["edges"] = "1"
            case "--colour", "--color": options["colour"] = value(a)
            case "--lighting":
                let l = value(a).lowercased()
                guard ["studio", "window", "overcast", "sunset"].contains(l) else { Self.fail("--lighting: studio, window, overcast or sunset") }
                options["lighting"] = l
            case "--view":
                let v = value(a).lowercased()
                guard ["iso", "threequarter", "front", "back", "left", "right", "top"].contains(v) else {
                    Self.fail("--view: iso, front, back, left, right or top")
                }
                options["view"] = v
            case "--ortho": options["ortho"] = "1"
            case "--up":
                let v = value(a).lowercased()
                guard ["y", "z"].contains(v) else { Self.fail("--up: y or z") }
                options["up"] = v
            case "--views": options["sheet"] = "1"
            case "--dimensions": options["dimensions"] = "1"
            case "--section":
                let v = value(a).lowercased()
                guard ["x", "y", "z", "off"].contains(v) else { Self.fail("--section: x, y or z") }
                options["section"] = v
            case "--transparent": options["transparent"] = "1"
            case "--floor":
                let v = value(a).lowercased()
                guard ["matte", "glossy"].contains(v) else { Self.fail("--floor: matte or glossy") }
                options["floor"] = v
            case "--dof": options["dof"] = "1"
            case "--denoise":
                let v = value(a).lowercased()
                guard ["on", "off"].contains(v) else { Self.fail("--denoise: on or off") }
                options["denoise"] = v == "on" ? "1" : "0"
            case "--samples": options["samples"] = String(max(Int(number(a)), 1))
            case "--spin": spin = true
            case "--seconds": seconds = max(number(a), 0.5)
            case "--fps": fps = min(max(number(a), 1), 60)
            case "--timeout": timeout = number(a)
            default:
                if a.hasPrefix("-") { Self.fail("unknown option \(a) (see --help)") }
                inputs.append(path(a).standardizedFileURL)
            }
            i += 1
        }
        if inputs.isEmpty { print(Self.usage); exit(2) }
        if output != nil, inputs.count > 1 { Self.fail("-o takes one input; use -d for several") }
        if format.isEmpty { format = output?.pathExtension.lowercased() ?? "" }
        if format.isEmpty { format = spin ? "mp4" : "png" }
        if format == "jpeg" { format = "jpg" }
        if format == "tif" { format = "tiff" }
        if spin {
            guard ["mp4", "mov", "gif"].contains(format) else { Self.fail("--spin writes mp4, mov or gif") }
        } else if format == "heic" {
            Self.fail("can't write 'heic' on Linux: use avif, png or jpg")
        } else {
            guard Self.formats.contains(format) else { Self.fail("can't write '\(format)': use png, jpg, avif, tiff, gif or bmp") }
        }
        if let outdir { try? FileManager.default.createDirectory(at: outdir, withIntermediateDirectories: true) }
    }

    /// The picture size: width x height, 4:3 if only one is given, 1600 x 1200 by default.
    var pixels: (Int, Int) {
        switch (width > 0, height > 0) {
        case (true, true): return (width, height)
        case (true, false): return (width, Int((Double(width) * 3 / 4).rounded()))
        case (false, true): return (Int((Double(height) * 4 / 3).rounded()), height)
        default: return (1600, 1200)
        }
    }

    /// The Mac's rule (BlinkRenderRequest.size): content with a natural size keeps its
    /// shape (one side given sets the other; both give the largest size inside); content
    /// without one fills width x height (pixels).
    func size(natural: (Double, Double)?) -> (Int, Int) {
        guard let (nw, nh) = natural, nw > 0, nh > 0 else { return pixels }
        let w = Double(width), h = Double(height)
        switch (width > 0, height > 0) {
        case (true, true):
            let k = min(w / nw, h / nh)
            return (Int((nw * k).rounded()), Int((nh * k).rounded()))
        case (true, false): return (width, Int((nh * w / nw).rounded()))
        case (false, true): return (Int((nw * h / nh).rounded()), height)
        default: return (Int(nw.rounded()), Int(nh.rounded()))
        }
    }

    /// The size in points to lay a page out at, for a picture of `px` pixels.
    func points(_ px: (Int, Int)) -> (Int, Int) {
        (Int((Double(px.0) / scale).rounded()), Int((Double(px.1) / scale).rounded()))
    }

    func outputURL(for url: URL) -> URL {
        output ?? (outdir ?? url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent + "." + format)
    }
}
