import Foundation

/// The command line of `blink render`, as the Mac's RenderCLI takes it (same options, same
/// messages), for the files this build renders.
struct Options {
    static let usage = """
    usage: blink render FILE... [options]

    Turns a file into a picture. This build (Linux) renders 3D models: STL, 3MF, STEP and OBJ.

      -o, --output PATH     output file (one input only)
      -d, --outdir DIR      folder for the outputs (default: next to each input)
      -w, --width PX        width in pixels
      -h, --height PX       height in pixels
                            The picture fills width x height (4:3 if only one is given).
                            Default: 1600 wide.
      -f, --format FMT      png (default), jpg, avif, tiff, gif or bmp; or taken from
                            --output's extension
      -q, --quality Q       0-1 for jpg/avif (default 0.9)
          --look L          fast, shaded, studio or photo (ray traced); default: fast
          --material M      grey, clay, plastic, rubber, metal, anodised, glass, resin,
                            a colour as #RRGGBB (--colour #RRGGBB tints anodised), or file:
                            the colours and pictures in an OBJ file (its default when it has them)
          --backdrop B      dark or light (a pale studio floor with no horizon)
          --lighting L      studio, window, overcast or sunset
          --view V          iso (three-quarter, default), front, back, left, right, top
          --ortho           flat, orthographic view (no perspective)
          --up y|z          which axis is up (Z for STL and 3MF; Y for most OBJ, and for
                            STEP from Fusion 360 or SolidWorks)
          --views           a sheet of front, top, right and three-quarter views with
                            dimensions and the overall size
          --dimensions      width, depth and height drawn on the picture
          --section S       cut away half the model across x, y or z to show inside
          --transparent     just the model and its shadow, on transparency (png, tiff, avif)
          --floor F         matte (default) or glossy (a soft reflection)
          --dof             photo look: depth of field, focused on the model
          --edges           thin lines on sharp edges (not in the photo look)
          --samples N       photo look: rays per pixel (default 384; more = smoother, slower)
          --denoise on|off  photo look: smooth leftover grain (default on)
          --spin            a turntable video of the model turning once, as mp4 (default),
                            mov or gif
          --seconds S       --spin: length (default 6)
          --fps N           --spin: frames per second (default 30)
          --timeout S       photo look: stop adding samples after this long (default 20 per picture)
          --help

    Without -o, FILE.ext becomes FILE.ext.png (so it never overwrites the original).
    Prints each picture's path; exits 1 if any file failed.

    examples:
      blink render part.stl --look photo --material clay --backdrop light -w 2000
      blink render part.stl --spin --look studio -w 1280 -o part.mp4
      blink render part.stl --views --look studio --backdrop light -w 2400
      blink render part.stl --look photo --material glass --lighting window --dof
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
            case "--scale", "--page", "--time": _ = number(a)     // other file kinds: no effect on models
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

    func outputURL(for url: URL) -> URL {
        output ?? (outdir ?? url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent + "." + format)
    }
}
