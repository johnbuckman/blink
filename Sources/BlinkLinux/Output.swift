import Foundation
import CBlinkRender

/// Where the lighting panoramas and the font are: BLINK_RESOURCES, or next to the
/// executable (share/blink beside its bin folder, or blink-resources beside it), or the
/// repository's Resources folder when run from a build.
enum Resources {
    /// The folder the blink executable is in (symlinks followed).
    static let exeDir: URL = {
        let exe = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath()
        return (FileManager.default.fileExists(atPath: "/proc/self/exe") ? exe
            : URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()).deletingLastPathComponent()
    }()

    static let dirs: [URL] = {
        var d: [URL] = []
        if let e = ProcessInfo.processInfo.environment["BLINK_RESOURCES"] { d.append(URL(fileURLWithPath: e)) }
        d += [exeDir.deletingLastPathComponent().appendingPathComponent("share/blink"), exeDir.appendingPathComponent("blink-resources")]
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources")
        d += [repo, repo.appendingPathComponent("linux")]
        return d
    }()

    static func url(_ name: String) -> URL? {
        dirs.lazy.map { $0.appendingPathComponent(name) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Programs blink render hands work to (ffmpeg for AVIF, TIFF, GIF and the turntable videos).
enum Tools {
    static func find(_ name: String) -> String? {
        if let e = ProcessInfo.processInfo.environment["BLINK_" + name.uppercased()], FileManager.default.isExecutableFile(atPath: e) { return e }
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "") + ":/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin"
        for dir in path.split(separator: ":") {
            let p = String(dir) + "/" + name
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Runs a program and returns what it printed (nil if it couldn't run or failed).
    static func output(_ exe: String, _ args: [String], allowFailure: Bool = false) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 || allowFailure ? data : nil
    }

    /// Runs a program; true if it exits 0. stdin, if given, is fed by `feed`.
    @discardableResult
    /// `env` adds to the environment; after `timeout` seconds the program is stopped.
    static func run(_ exe: String, _ args: [String], env: [String: String] = [:], timeout: Double? = nil,
                    quiet: Bool = false, feed: ((FileHandle) -> Void)? = nil) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        let input = feed != nil ? Pipe() : nil
        // Never the caller's stdin: ffmpeg would eat a `while read` loop's next line.
        if let input { p.standardInput = input } else { p.standardInput = FileHandle.nullDevice }
        do { try p.run() } catch { return false }
        // Read the tool's messages on another thread, so a chatty tool can't fill the pipe and stall.
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box(), done = DispatchSemaphore(value: 0)
        let errHandle = err.fileHandleForReading
        Thread { box.data = errHandle.readDataToEndOfFile(); done.signal() }.start()
        if let input, let feed {
            feed(input.fileHandleForWriting)
            try? input.fileHandleForWriting.close()
        }
        if let timeout {
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            p.waitUntilExit()
            killer.cancel()
        } else {
            p.waitUntilExit()
        }
        done.wait()
        let errText = box.data
        if p.terminationStatus != 0, !errText.isEmpty, !quiet {
            FileHandle.standardError.write(Data("blink render: \(URL(fileURLWithPath: exe).lastPathComponent): ".utf8) + errText.suffix(600))
        }
        return p.terminationStatus == 0
    }
}

enum Writer {
    /// Writes a picture in `format`. Formats without transparency get a white background.
    static func write(_ c: Canvas, to url: URL, format: String, quality: Double, transparent: Bool) -> Bool {
        let keepsAlpha = transparent ? ["png", "tiff", "gif", "avif"] : ["png", "tiff", "gif"]
        let img = keepsAlpha.contains(format) ? c : flattened(c)
        try? FileManager.default.removeItem(at: url)
        switch format {
        case "png":
            stbi_write_png_compression_level = 6
            return img.pixels.withUnsafeBufferPointer { stbi_write_png(url.path, Int32(img.width), Int32(img.height), 4, $0.baseAddress, img.width * 4) } != 0
        case "jpg":
            return img.pixels.withUnsafeBufferPointer {
                stbi_write_jpg(url.path, Int32(img.width), Int32(img.height), 4, $0.baseAddress, Int32(max(1, min(100, quality * 100))))
            } != 0
        case "bmp":
            return img.pixels.withUnsafeBufferPointer { stbi_write_bmp(url.path, Int32(img.width), Int32(img.height), 4, $0.baseAddress) } != 0
        default:
            // AVIF, TIFF and GIF: through ffmpeg, from a PNG.
            guard let ffmpeg = Tools.find("ffmpeg") else {
                FileHandle.standardError.write(Data("blink render: writing \(format) needs ffmpeg\n".utf8))
                return false
            }
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".blink-\(getpid())-\(url.lastPathComponent).png")
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard write(img, to: tmp, format: "png", quality: quality, transparent: true) else { return false }
            var args = ["-y", "-loglevel", "error", "-i", tmp.path]
            switch format {
            case "avif":
                let crf = Int((1 - quality) * 50 + 8)
                args += ["-c:v", "libaom-av1", "-still-picture", "1", "-crf", String(crf), "-b:v", "0", "-cpu-used", "6",
                         "-pix_fmt", "yuv444p", "-f", "avif"]
            case "tiff": args += ["-c:v", "tiff", "-pix_fmt", "rgba", "-f", "image2"]
            case "gif": args += ["-filter_complex", "split[a][b];[a]palettegen=reserve_transparent=1[p];[b][p]paletteuse", "-f", "gif"]
            default: break
            }
            return Tools.run(ffmpeg, args + [url.path])
        }
    }

    /// The picture over white, opaque.
    static func flattened(_ c: Canvas) -> Canvas {
        let o = Canvas(width: c.width, height: c.height, fill: (1, 1, 1, 1))
        o.draw(c, x: 0, y: 0)
        return o
    }

    /// A video of the frames: mp4 or mov (H.264), or an endlessly looping gif, by ffmpeg.
    static func video(_ frames: [Canvas], to url: URL, format: String, fps: Double) -> Bool {
        guard let first = frames.first, let ffmpeg = Tools.find("ffmpeg") else {
            FileHandle.standardError.write(Data("blink render: --spin needs ffmpeg\n".utf8))
            return false
        }
        let w = first.width & ~1, h = first.height & ~1        // H.264 wants even sizes
        var args = ["-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "rgba", "-s", "\(w)x\(h)",
                    "-r", String(format: "%g", fps), "-i", "-"]
        if format == "gif" {
            args += ["-filter_complex", "split[a][b];[a]palettegen[p];[b][p]paletteuse", "-loop", "0", "-f", "gif"]
        } else {
            args += ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-b:v", String(max(w * h * 8, 4_000_000)),
                     "-movflags", "+faststart", "-f", format == "mov" ? "mov" : "mp4"]
        }
        try? FileManager.default.removeItem(at: url)
        return Tools.run(ffmpeg, args + [url.path]) { pipe in
            for f in frames {
                let flat = flattened(f)
                var data = Data(capacity: w * h * 4)
                flat.pixels.withUnsafeBufferPointer { b in
                    for y in 0..<h { data.append(UnsafeBufferPointer(rebasing: b[(y * f.width * 4)..<(y * f.width * 4 + w * 4)])) }
                }
                pipe.write(data)
            }
        }
    }
}

/// With BLINK_VERBOSE set, prints how long each stage took (to standard error).
enum Trace {
    static let on = ProcessInfo.processInfo.environment["BLINK_VERBOSE"] != nil
    nonisolated(unsafe) private static var last = Date()
    static func start() { last = Date() }
    static func mark(_ what: @autoclosure () -> String) {
        guard on else { return }
        let now = Date()
        FileHandle.standardError.write(Data(String(format: "blink render: %-24@ %6.3f s\n", what() as NSString, now.timeIntervalSince(last)).utf8))
        last = now
    }
}

/// Scratch folders for intermediate files, removed when blink exits.
enum Scratch {
    nonisolated(unsafe) private static var made: [URL] = []
    static func folder() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("blink-render-\(getpid())-\(made.count)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        made.append(u)
        return u
    }
    static func clean() {
        guard ProcessInfo.processInfo.environment["BLINK_KEEP"] == nil else { return }
        for u in made { try? FileManager.default.removeItem(at: u) } }
}
