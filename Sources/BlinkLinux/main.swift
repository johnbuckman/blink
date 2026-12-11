import Foundation
import BlinkModel
import CBlinkRender
import BlinkDocs

// blink render, without a Mac: `blink render FILE... [options]`, with the same options and
// output as the Mac's RenderCLI. 3D models on the CPU; other files through Linux tools.

Trace.start()
var args = Array(CommandLine.arguments.dropFirst())
if args.count == 2, args[0] == "--tune-default" {          // for tools/linux/tune.py
    var t = [Float](repeating: 0, count: Int(BR_TUNE_COUNT))
    br_tune_defaults(&t)
    for i in 0..<t.count where String(cString: br_tune_name(Int32(i))) == args[1] { print(t[i]) }
    exit(0)
}
if args.first == "render" { args.removeFirst() }
else if args.first == "--help" || args.isEmpty { print(Options.usage); exit(args.isEmpty ? 2 : 0) }
else if let a = args.first, !a.hasPrefix("-"), !FileManager.default.fileExists(atPath: a) {
    Options.fail("unknown command '\(a)': this build only does `blink render`")
}
atexit { Scratch.clean() }
signal(SIGINT) { _ in Scratch.clean(); exit(130) }
signal(SIGTERM) { _ in Scratch.clean(); exit(143) }
let opts = Options(args)
var failures = 0

func problem(_ url: URL, _ message: String) {
    failures += 1
    FileHandle.standardError.write(Data("blink render: \(url.path): \(message)\n".utf8))
}

/// Writes a finished picture, or says why it couldn't.
func finish(_ url: URL, _ result: Result<Canvas, RenderFailure>) {
    switch result {
    case .failure(let f): problem(url, f.message)
    case .success(let image):
        let out = opts.outputURL(for: url)
        guard out.standardizedFileURL.path != url.path else { problem(url, "won't overwrite the original"); return }
        Trace.mark("rendered")
        if Writer.write(image, to: out, format: opts.format, quality: opts.quality, transparent: opts.options["transparent"] == "1") {
            Trace.mark("written")
            print(out.path)
        } else {
            failures += 1
            FileHandle.standardError.write(Data("blink render: can't write \(out.path)\n".utf8))
        }
    }
}

for url in opts.inputs {
    guard FileManager.default.fileExists(atPath: url.path) else { problem(url, "no such file"); continue }
    let kind = FileKind.of(url)
    if opts.spin && kind != .model { problem(url, "--spin is for 3D models"); continue }
    switch kind {
    case .model: renderModel(url)
    case .image:
        guard let pic = Pictures.load(url) else { problem(url, "can't read this picture"); continue }
        let (w, h) = opts.size(natural: (Double(pic.width), Double(pic.height)))
        finish(url, .success(Pictures.resized(pic, w, h)))
    case .pdf: finish(url, PDF.render(url, opts))
    case .video: finish(url, Media.videoFrame(url, opts))
    case .audio: finish(url, Media.waveform(url, opts))
    case .gpx: finish(url, Map.render(url, opts))
    case .word: finish(url, Office.word(url, opts))
    case .spreadsheet: finish(url, Office.thumbnail(url, opts))
    case .text, .csv, .xlsx, .markdown, .email:
        let px = opts.size(natural: nil), pt = opts.points(px)
        let html: String?
        switch kind {
        case .text: html = Pages.text(readTextFile(url))
        case .csv: html = Pages.csv(url, viewHeight: pt.1)
        case .xlsx: html = Pages.xlsx(url, viewHeight: pt.1)
        case .markdown: html = Pages.markdown(url)
        default: html = Pages.email(url)
        }
        guard let html else { problem(url, "can't read this file"); continue }
        finish(url, Web.render(html, points: pt, pixels: px, scale: opts.scale,
                               base: kind == .markdown ? url.deletingLastPathComponent() : nil, timeout: opts.timeout))
    default: finish(url, .failure(.unsupported("this build of blink render can't show \(kind) files yet")))
    }
}
exit(failures > 0 ? 1 : 0)

func renderModel(_ url: URL) {
    let mesh: STLMesh
    switch STLMesh.source(url) {
    case .ready(let m): mesh = m
    case .failed(let message): problem(url, message); return
    case .convert(let work):
        switch work() {
        case .success(let m): mesh = m
        case .failure(let e): problem(url, e.message); return
        }
    }
    Trace.mark("read model")
    let r = ModelRenderer(mesh)
    Trace.mark("set up")
    r.apply(opts.options)
    let look = opts.look.flatMap { STLLook(name: $0) } ?? .fast
    let (w, h) = opts.pixels
    let samples = Int(opts.options["samples"] ?? "") ?? 384
    let denoise = opts.options["denoise"] != "0"
    let view = opts.options["view"].flatMap { STLView(rawValue: $0.lowercased() == "threequarter" ? "iso" : $0.lowercased()) } ?? .threeQuarter
    let out = opts.outputURL(for: url)
    guard out.standardizedFileURL.path != url.path else { problem(url, "won't overwrite the original"); return }

    if opts.spin {
        let count = max(Int((opts.seconds * opts.fps).rounded()), 2)
        var frames: [Canvas] = []
        let started = Date()
        var ok = true
        for i in 0..<count {
            guard let img = r.render(look: look, view: view, angle: 360 * Double(i) / Double(count), width: w, height: h,
                                     samples: samples, denoise: denoise, seconds: opts.timeout) else {
                problem(url, "couldn't render frame \(i + 1)"); ok = false; break
            }
            if opts.options["dimensions"] == "1" { r.drawDimensions(on: img) }
            frames.append(img)
            if i == 0 || (i + 1) % 30 == 0 {
                let left = Date().timeIntervalSince(started) / Double(i + 1) * Double(count - i - 1)
                FileHandle.standardError.write(Data("blink render: frame \(i + 1)/\(count), about \(Int(left)) s left\n".utf8))
            }
        }
        guard ok else { return }
        if Writer.video(frames, to: out, format: opts.format, fps: opts.fps) { print(out.path) }
        else { failures += 1; FileHandle.standardError.write(Data("blink render: can't write \(out.path)\n".utf8)) }
        return
    }

    let image: Canvas?
    if opts.options["sheet"] == "1" {
        image = r.renderSheet(look: look, width: w, height: h, samples: samples, denoise: denoise, seconds: opts.timeout)
    } else {
        image = r.render(look: look, view: view, angle: 0, width: w, height: h, samples: samples, denoise: denoise, seconds: opts.timeout)
        if let image, opts.options["dimensions"] == "1" { r.drawDimensions(on: image) }
    }
    guard let image else { problem(url, "couldn't render it"); return }
    Trace.mark("rendered")
    if Writer.write(image, to: out, format: opts.format, quality: opts.quality, transparent: opts.options["transparent"] == "1") {
        Trace.mark("written")
        print(out.path)
    } else {
        failures += 1
        FileHandle.standardError.write(Data("blink render: can't write \(out.path)\n".utf8))
    }
}
