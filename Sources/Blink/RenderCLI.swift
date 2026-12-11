import AppKit
import BlinkDocs
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import BlinkShared

/// `blink render`: every kind of file Blink can show, turned into a picture, using the
/// same viewers as the windows. Runs as its own short-lived process (no Dock icon, no
/// menu-bar icon, no windows on screen) beside any Blink that is already running.
@MainActor enum RenderCLI {
    static let usage = """
    usage: blink render FILE... [options]

    Turns any file Blink can show into a picture: images, PDF, video, audio (waveform),
    3D models (STL, 3MF, STEP, OBJ), GPX tracks (map), Markdown, email, Word, Excel/CSV, text, and
    Office/iWork files (via Quick Look).

      -o, --output PATH     output file (one input only)
      -d, --outdir DIR      folder for the outputs (default: next to each input)
      -w, --width PX        width in pixels
      -h, --height PX       height in pixels
                            Pictures, video frames and PDF pages keep their shape: give
                            one side, or both for the largest size that fits inside.
                            Other files fill width x height (4:3 if only one is given).
                            Default: 1600 wide.
      -f, --format FMT      png (default), jpg, heic, avif, tiff, gif, bmp; or taken
                            from --output's extension
      -q, --quality Q       0-1 for jpg/heic/avif (default 0.9)
          --scale S         pixels per point for text and controls (default 2 = Retina)
          --page N          PDF page, from 1 (default 1)
          --time S          video: seconds in (default: a tenth of the way through)
          --look L          STL: fast, shaded, studio or photo (ray traced); default: as last
                            chosen in Blink
      --material M      3D: grey, clay, plastic, rubber, metal, anodised, glass, resin,
                        a colour as #RRGGBB (--colour #RRGGBB tints anodised), or file:
                        the colours and pictures in an OBJ file (its default when it has them)
      --backdrop B      STL: dark or light (a pale studio floor with no horizon)
      --lighting L      STL: studio, window, overcast or sunset
      --view V          STL: iso (three-quarter, default), front, back, left, right, top
      --ortho           STL: flat, orthographic view (no perspective)
      --up y|z          3D: which axis is up (Z for STL and 3MF; Y for most OBJ, and for
                        STEP from Fusion 360 or SolidWorks)
      --views           STL: a sheet of front, top, right and three-quarter views with
                        dimensions and the overall size
      --dimensions      STL: width, depth and height drawn on the picture
      --section S       STL: cut away half the model across x, y or z to show inside
      --transparent     STL: just the model and its shadow, on transparency (png, tiff,
                        heic, avif)
      --floor F         STL: matte (default) or glossy (a soft reflection)
      --dof             STL photo look: depth of field, focused on the model
      --edges           STL: thin lines on sharp edges (not in the photo look)
      --samples N       STL photo look: rays per pixel (default 384; more = smoother, slower)
      --denoise on|off  STL photo look: smooth leftover grain (default on)
      --spin            STL: a turntable video of the model turning once, as mp4 (default),
                        mov or gif
      --seconds S       --spin: length (default 6)
      --fps N           --spin: frames per second (default 30)
          --timeout S       wait this long for web pages, maps, Quick Look (default 20)
          --help

    Without -o, FILE.ext becomes FILE.ext.png (so it never overwrites the original).
    Prints each picture's path; exits 1 if any file failed.

    examples:
      blink render part.stl --look photo --material clay --backdrop light -w 2000
      blink render part.stl --spin --look studio -w 1280 -o part.mp4
      blink render part.stl --views --look studio --backdrop light -w 2400
      blink render part.stl --look photo --material glass --lighting window --dof
      blink render part.stl --look photo --transparent --dimensions -o part.png
      blink render report.pdf --page 3 -w 1200 -f jpg
      blink render clip.mov --time 12.5 -o frame.png
      blink render *.md -d previews -w 1000
    """

    private static var inputs: [URL] = []
    private static var output: URL?
    private static var outdir: URL?
    private static var format = ""
    private static var quality = 0.9
    private static let request = RenderRequest()
    private static var failures = 0
    private static var spin = false
    private static var seconds = 6.0
    private static var fps = 30.0
    /// Keeps the current viewer and its off-screen window alive while it renders.
    private static var current: (Viewer, NSWindow)?

    static func main(_ args: [String]) -> Never {
        parse(args)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)     // no Dock icon, never takes focus
        app.appearance = NSAppearance(named: .aqua)   // documents as on paper, whatever the Mac's dark mode
        DispatchQueue.main.async { next() }
        app.run()        // next() exits when the last file is done
        exit(failures > 0 ? 1 : 0)
    }

    // MARK: Arguments

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("blink render: \(message)\n".utf8))
        exit(2)
    }

    private static func parse(_ args: [String]) {
        var i = 0
        func value(_ name: String) -> String {
            i += 1
            guard i < args.count else { fail("\(name) needs a value") }
            return args[i]
        }
        func number(_ name: String) -> Double {
            let v = value(name)
            guard let d = Double(v), d >= 0 else { fail("\(name): '\(v)' isn't a number") }
            return d
        }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--help": print(usage); exit(0)
            case "-o", "--output": output = URL(fileURLWithPath: (value(a) as NSString).expandingTildeInPath)
            case "-d", "--outdir": outdir = URL(fileURLWithPath: (value(a) as NSString).expandingTildeInPath, isDirectory: true)
            case "-w", "--width": request.width = Int(number(a))
            case "-h", "--height": request.height = Int(number(a))
            case "-f", "--format": format = value(a).lowercased()
            case "-q", "--quality": quality = min(number(a), 1)
            case "--scale": request.scale = max(CGFloat(number(a)), 0.25)
            case "--page": request.page = max(Int(number(a)), 1)
            case "--time": request.time = number(a)
            case "--look":
                let l = value(a).lowercased()
                guard ["fast", "shaded", "studio", "photo"].contains(l) else { fail("--look: fast, shaded, studio or photo") }
                request.look = l
            case "--material": request.options["material"] = value(a)
            case "--backdrop":
                let b = value(a).lowercased()
                guard ["dark", "light"].contains(b) else { fail("--backdrop: dark or light") }
                request.options["backdrop"] = b
            case "--edges": request.options["edges"] = "1"
            case "--colour", "--color": request.options["colour"] = value(a)
            case "--lighting":
                let l = value(a).lowercased()
                guard ["studio", "window", "overcast", "sunset"].contains(l) else { fail("--lighting: studio, window, overcast or sunset") }
                request.options["lighting"] = l
            case "--view":
                let v = value(a).lowercased()
                guard ["iso", "threequarter", "front", "back", "left", "right", "top"].contains(v) else {
                    fail("--view: iso, front, back, left, right or top")
                }
                request.options["view"] = v
            case "--ortho": request.options["ortho"] = "1"
            case "--up":
                let v = value(a).lowercased()
                guard ["y", "z"].contains(v) else { fail("--up: y or z") }
                request.options["up"] = v
            case "--views": request.options["sheet"] = "1"
            case "--dimensions": request.options["dimensions"] = "1"
            case "--section":
                let v = value(a).lowercased()
                guard ["x", "y", "z", "off"].contains(v) else { fail("--section: x, y or z") }
                request.options["section"] = v
            case "--transparent": request.options["transparent"] = "1"
            case "--floor":
                let v = value(a).lowercased()
                guard ["matte", "glossy"].contains(v) else { fail("--floor: matte or glossy") }
                request.options["floor"] = v
            case "--dof": request.options["dof"] = "1"
            case "--denoise":
                let v = value(a).lowercased()
                guard ["on", "off"].contains(v) else { fail("--denoise: on or off") }
                request.options["denoise"] = v == "on" ? "1" : "0"
            case "--samples": request.options["samples"] = String(max(Int(number(a)), 1))
            case "--spin": spin = true
            case "--seconds": seconds = max(number(a), 0.5)
            case "--fps": fps = min(max(number(a), 1), 60)
            case "--timeout": request.timeout = number(a)
            default:
                if a.hasPrefix("-") { fail("unknown option \(a) (see --help)") }
                inputs.append(URL(fileURLWithPath: (a as NSString).expandingTildeInPath).standardizedFileURL)
            }
            i += 1
        }
        if inputs.isEmpty { print(usage); exit(2) }
        if output != nil, inputs.count > 1 { fail("-o takes one input; use -d for several") }
        if format.isEmpty { format = output?.pathExtension.lowercased() ?? "" }
        if format.isEmpty { format = spin ? "mp4" : "png" }
        if format == "jpeg" { format = "jpg" }
        if format == "tif" { format = "tiff" }
        if spin {
            guard ["mp4", "mov", "gif"].contains(format) else { fail("--spin writes mp4, mov or gif") }
        } else {
            guard formats[format] != nil else { fail("can't write '\(format)': use png, jpg, heic, avif, tiff, gif or bmp") }
        }
        if let outdir {
            try? FileManager.default.createDirectory(at: outdir, withIntermediateDirectories: true)
        }
    }

    private static let formats: [String: String] = [
        "png": "public.png", "jpg": "public.jpeg", "heic": "public.heic", "avif": "public.avif",
        "tiff": "public.tiff", "gif": "com.compuserve.gif", "bmp": "com.microsoft.bmp",
    ]

    // MARK: Rendering

    private static func next() {
        if let (viewer, window) = current {
            viewer.tearDown()
            window.orderOut(nil)
            current = nil
        }
        guard !inputs.isEmpty else { exit(failures > 0 ? 1 : 0) }
        let url = inputs.removeFirst()
        guard FileManager.default.fileExists(atPath: url.path) else {
            report(url, nil, "no such file")
            return next()
        }
        let kind = FileKind.of(url)
        if spin, kind != .model {
            report(url, nil, "--spin is for STL models")
            return next()
        }
        if kind == .image {
            report(url, renderImageFile(url), "can't read this picture")
            return next()
        }

        // Everything else goes through its viewer, laid out in a window off screen.
        let viewer = kind.makeViewer(url)
        let canvas = request.size(natural: kind == .audio ? NSSize(width: 1600, height: 400) : nil)
        let points = request.points(canvas)
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: points.width, height: points.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = viewer.view
        window.orderFrontRegardless()        // off screen, but "visible", so web views draw
        viewer.view.layoutSubtreeIfNeeded()
        viewer.didAppear()
        current = (viewer, window)

        if spin {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { turntable(url, viewer: viewer, canvas: canvas) }
            return
        }

        var finished = false
        let timeout = DispatchWorkItem {
            guard !finished else { return }
            finished = true
            report(url, nil, "timed out")
            next()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + request.timeout + 10, execute: timeout)
        // A moment for text, tables and Word documents to lay themselves out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            viewer.renderImage(request, canvas: canvas) { image in
                guard !finished else { return }
                finished = true
                timeout.cancel()
                report(url, image, "couldn't render it")
                DispatchQueue.main.async { next() }
            }
        }
    }

    // MARK: Turntable videos

    /// Renders the model turning once around, frame by frame, then writes the video.
    private static func turntable(_ url: URL, viewer: Viewer, canvas: NSSize) {
        let count = max(Int((seconds * fps).rounded()), 2)
        var frames: [CGImage] = []
        let started = Date()
        func frame(_ i: Int) {
            guard i < count else { return writeVideo(url, frames: frames) }
            request.angle = 360 * Double(i) / Double(count)
            viewer.renderImage(request, canvas: canvas) { image in
                guard let image else { return report(url, nil, "couldn't render frame \(i + 1)"); }
                frames.append(image)
                if i == 0 || (i + 1) % 30 == 0 {
                    let left = Date().timeIntervalSince(started) / Double(i + 1) * Double(count - i - 1)
                    FileHandle.standardError.write(Data("blink render: frame \(i + 1)/\(count), about \(Int(left)) s left\n".utf8))
                }
                DispatchQueue.main.async { frame(i + 1) }
            }
        }
        frame(0)
    }

    private static func outputURL(for url: URL) -> URL {
        output ?? (outdir ?? url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent + "." + format)
    }

    private static func writeVideo(_ url: URL, frames: [CGImage]) {
        let out = outputURL(for: url)
        try? FileManager.default.removeItem(at: out)
        func done(_ ok: Bool) {
            if ok { print(out.path) } else {
                failures += 1
                FileHandle.standardError.write(Data("blink render: can't write \(out.path)\n".utf8))
            }
            DispatchQueue.main.async { next() }
        }
        guard let first = frames.first else { return done(false) }
        if format == "gif" {
            guard let dest = CGImageDestinationCreateWithURL(out as CFURL, "com.compuserve.gif" as CFString, frames.count, nil)
            else { return done(false) }
            CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            let props = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps]] as CFDictionary
            for f in frames { CGImageDestinationAddImage(dest, f, props) }
            return done(CGImageDestinationFinalize(dest))
        }
        // H.264 wants even sizes.
        let w = first.width & ~1, h = first.height & ~1
        guard let writer = try? AVAssetWriter(outputURL: out, fileType: format == "mov" ? .mov : .mp4) else { return done(false) }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(w * h * 8, 4_000_000)],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        guard writer.startWriting() else { return done(false) }
        writer.startSession(atSourceTime: .zero)
        for (i, f) in frames.enumerated() {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            guard let pool = adaptor.pixelBufferPool else { return done(false) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { return done(false) }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.setFillColor(.white)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                ctx.draw(f, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps.rounded())))
        }
        input.markAsFinished()
        writer.finishWriting { DispatchQueue.main.async { done(writer.status == .completed) } }
    }

    /// Pictures straight through ImageIO: upright (EXIF rotation applied), first frame
    /// of an animation, scaled to the requested size.
    private static func renderImageFile(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              var h = props[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
        let px = request.size(natural: NSSize(width: w, height: h))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(px.width, px.height)),
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return resized(thumb, to: px)
    }

    private static func report(_ url: URL, _ image: CGImage?, _ problem: String) {
        guard let image else {
            failures += 1
            FileHandle.standardError.write(Data("blink render: \(url.path): \(problem)\n".utf8))
            return
        }
        let name = url.lastPathComponent + "." + format
        let out = output ?? (outdir ?? url.deletingLastPathComponent()).appendingPathComponent(name)
        guard out.standardizedFileURL.path != url.path else {
            failures += 1
            FileHandle.standardError.write(Data("blink render: \(url.path): won't overwrite the original\n".utf8))
            return
        }
        // Formats without transparency get a white background instead of black.
        let keepsAlpha = request.options["transparent"] == "1" ? ["png", "tiff", "gif", "heic", "avif"] : ["png", "tiff", "gif"]
        let opaque = !keepsAlpha.contains(format)
        let final = opaque ? (resized(image, to: NSSize(width: image.width, height: image.height), background: .white) ?? image) : image
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, formats[format]! as CFString, 1, nil) else {
            failures += 1
            FileHandle.standardError.write(Data("blink render: can't write \(out.path)\n".utf8))
            return
        }
        CGImageDestinationAddImage(dest, final, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        if CGImageDestinationFinalize(dest) {
            print(out.path)
        } else {
            failures += 1
            FileHandle.standardError.write(Data("blink render: can't write \(out.path)\n".utf8))
        }
    }
}

/// The options from the command line, as the viewers see them.
final class RenderRequest: NSObject, BlinkRenderRequest {
    var width = 0
    var height = 0
    var scale: CGFloat = 2
    var page = 1
    var time: Double = -1
    var look: String?
    var angle: Double = 0
    var options: [String: String] = [:]
    var timeout: Double = 20
}
