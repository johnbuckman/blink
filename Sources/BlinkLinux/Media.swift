import Foundation

/// Video frames and audio waveforms, through ffmpeg, drawn as the Mac draws them.
enum Media {
    /// The length in seconds (ffprobe), or nil.
    static func duration(_ url: URL) -> Double? {
        guard let probe = Tools.find("ffprobe"),
              let out = Tools.output(probe, ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", url.path]),
              let d = Double(String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return d
    }

    /// The frame at --time (default: a tenth of the way in), upright, at the Mac's size.
    static func videoFrame(_ url: URL, _ o: Options) -> Result<Canvas, RenderFailure> {
        guard let ffmpeg = Tools.find("ffmpeg") else { return .failure(.missingTool("ffmpeg")) }
        let total = duration(url) ?? 0
        let at = o.time >= 0 ? min(o.time, max(total - 0.01, 0)) : total / 10
        let png = Scratch.folder().appendingPathComponent("frame.png")
        // Untagged video: the Mac (CoreVideo) takes HD as BT.709 and smaller as BT.601;
        // ffmpeg would take all of it as BT.601.
        var filter = "format=rgba"
        if let probe = Tools.find("ffprobe"),
           let out = Tools.output(probe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=height,color_space",
                                          "-of", "csv=p=0", url.path]) {
            let f = String(decoding: out, as: UTF8.self).split(whereSeparator: { $0 == "," || $0 == "\n" }).map(String.init)
            if f.count >= 2, f[1] == "unknown" || f[1].isEmpty, let h = Int(f[0]) {
                filter = "scale=in_color_matrix=\(h >= 720 ? "bt709" : "bt601"):in_range=tv," + filter
            }
        }
        // -ss before -i seeks exactly (ffmpeg decodes from the keyframe before); ffmpeg
        // turns the frame as the video's rotation says.
        guard Tools.run(ffmpeg, ["-v", "error", "-y", "-ss", String(format: "%.3f", at), "-i", url.path,
                                 "-frames:v", "1", "-vf", filter, png.path]),
              let frame = Pictures.stbLoad(png.path) else { return .failure(.unreadable("can't read a frame of this video")) }
        let (w, h) = o.size(natural: (Double(frame.width), Double(frame.height)))
        return .success(Pictures.resized(frame, w, h))
    }

    /// The loudest sample in each 1/200 s, 0…1 (scaled to the loudest), and the length.
    static func peaks(_ url: URL) -> ([Float], Double)? {
        guard let ffmpeg = Tools.find("ffmpeg") else { return nil }
        let rate = 44100
        guard let data = Tools.output(ffmpeg, ["-v", "error", "-i", url.path, "-vn", "-ac", "1", "-ar", "\(rate)",
                                               "-f", "f32le", "-"]), data.count >= 4 else { return nil }
        let count = data.count / 4
        let perSlice = rate / 200
        var peaks = [Float](repeating: 0, count: count / perSlice + 1)
        data.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Float.self)
            for i in 0..<count {
                let v = abs(s[i])
                if v > peaks[i / perSlice] { peaks[i / perSlice] = v }
            }
        }
        let loudest = max(peaks.max() ?? 1, 0.001)
        return (peaks.map { min(1, $0 / loudest) }, Double(count) / Double(rate))
    }

    /// The Mac's waveform view, as `blink render` shows it: the whole sound, the playhead at
    /// the start, the times along the top. Laid out in points (1600 x 400 px by default).
    static func waveform(_ url: URL, _ o: Options) -> Result<Canvas, RenderFailure> {
        guard Tools.find("ffmpeg") != nil else { return .failure(.missingTool("ffmpeg")) }
        guard let (peaks, duration) = peaks(url) else { return .failure(.unreadable("can't read this sound")) }
        let (W, H) = o.size(natural: (1600, 400))
        let k = Double(W) / Double(o.points((W, H)).0)          // pixels per point
        let pw = Double(W) / k, ph = Double(H) / k
        let c = Canvas(width: W, height: H, fill: (0.12, 0.12, 0.12, 1))
        // The track: 16 pt in from the sides, below a 30 pt band for the times, 10 pt in.
        let rx = 16.0, rw = pw - 32, ry = 30.0 + 10, rh = ph - 30 - 20
        guard rw > 1, rh > 1 else { return .success(c) }
        let span = max(duration, 0.001)
        let columns = max(1, Int(rw))
        let grey: (Float, Float, Float) = (0.55, 0.55, 0.55)
        let accent: (Float, Float, Float) = (0, 0.478, 1)
        for col in 0..<columns {
            let t0 = span * Double(col) / Double(columns), t1 = span * Double(col + 1) / Double(columns)
            let a = min(Int(t0 * 200), peaks.count - 1)
            let b = max(a + 1, min(Int(t1 * 200), peaks.count))
            let v = Double(peaks[a..<min(b, peaks.count)].max() ?? 0)
            let h = max(1, v * rh)
            let px = rx + Double(col)
            c.rect(px * k, (ry + rh / 2 - h / 2) * k, k, h * k, px <= rx ? accent : grey)
        }
        // The playhead, at the start (clipped to the track, 1 pt to its left).
        c.rect((rx - 1) * k, (ry - 8) * k, 2 * k, (rh + 16) * k, (1, 0.231, 0.188))
        func clock(_ s: Double) -> String { String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60)) }
        c.text(clock(0) + " / " + clock(duration), x: 16 * k, y: 8 * k, size: 12 * k, (0.85, 0.85, 0.85))
        return .success(c)
    }
}

/// Why a file couldn't be rendered, in the words blink render prints.
enum RenderFailure: Error {
    case missingTool(String)
    case unreadable(String)
    case unsupported(String)

    var message: String {
        switch self {
        case .missingTool(let t): return "needs \(t), which isn't installed (see the README)"
        case .unreadable(let m), .unsupported(let m): return m
        }
    }
}
