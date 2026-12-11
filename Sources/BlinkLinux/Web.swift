import Foundation

/// Web pages drawn by headless Chromium: Markdown, email, text and tables are turned into
/// HTML that looks like the Mac's views, then photographed at the canvas size.
enum Web {
    static func chromium() -> String? {
        for n in ["chromium", "chromium-browser", "google-chrome", "google-chrome-stable", "chrome"] {
            if let p = Tools.find(n) { return p }
        }
        let mac = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        return FileManager.default.isExecutableFile(atPath: mac) ? mac : nil
    }

    /// The families pages ask for, as Linux has them: the Mac's system font is Inter (bundled),
    /// its monospaced font DejaVu Sans Mono (the same width as SF Mono).
    static let sans = "-apple-system, Inter, system-ui, sans-serif, \"Blink Emoji\""
    static let mono = "\"SF Mono\", Menlo, \"DejaVu Sans Mono\", monospace, \"Blink Emoji\""

    /// Fonts every page gets as web fonts (Chromium's own default sans-serif is Arial, and
    /// old fontconfig, as on Ubuntu 16.04, can't read colour fonts, so neither can be left to
    /// fallback): the Mac's system-font names (-apple-system, BlinkMacSystemFont) become
    /// Inter in its weights, and those and the emoji names get colour emoji
    /// (share/blink/fonts/NotoColorEmoji.ttf, if installed) for emoji code points. None of
    /// these names is a real font on Linux, so nothing real is hidden.
    static let fontStyle: String = {
        var faces: [String] = []
        let system = ["-apple-system", "BlinkMacSystemFont"]
        let weights = [("Regular", "100 450"), ("Medium", "451 550"), ("SemiBold", "551 650"), ("Bold", "651 900")]
        for name in system {
            for (w, range) in weights {
                for italic in [false, true] {
                    let file = italic ? (w == "Regular" ? "Inter-Italic" : "Inter-\(w)Italic") : "Inter-\(w)"
                    guard let f = Resources.url("fonts/\(file).ttf") else { continue }
                    faces.append("@font-face { font-family: \"\(name)\"; src: url(\"\(f.absoluteString)\"); font-weight: \(range); font-style: \(italic ? "italic" : "normal"); }")
                }
            }
        }
        if let f = Resources.url("fonts/NotoColorEmoji.ttf") {
            let range = "U+00A9, U+00AE, U+203C, U+2049, U+2122, U+2139, U+2194-2199, U+21A9-21AA, U+231A-23FF, U+24C2, " +
                "U+25AA-25FE, U+2600-27BF, U+2934-2935, U+2B05-2B55, U+3030, U+303D, U+3297, U+3299, U+FE0F, U+200D, U+1F000-1FAFF, U+E0020-E007F"
            for name in system + ["Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", "Blink Emoji"] {
                faces.append("@font-face { font-family: \"\(name)\"; src: url(\"\(f.absoluteString)\"); unicode-range: \(range); }")
            }
        }
        return faces.joined(separator: "\n")
    }()

    /// Lets a locked-down page use those fonts (local files: they reach no network).
    static func withFonts(_ page: String) -> String {
        guard !fontStyle.isEmpty else { return page }
        return "<style>\(fontStyle)</style>" + page.replacingOccurrences(of: "font-src data:", with: "font-src data: file:")
    }

    /// A fontconfig file that adds Blink's own fonts (share/blink/fonts) to the system's,
    /// and makes Inter the default sans-serif and DejaVu Sans Mono the monospace.
    static func fontConfig(in dir: URL) -> URL? {
        guard let inter = Resources.url("fonts/Inter-Regular.ttf") else { return nil }
        let fonts = inter.deletingLastPathComponent().path
        // LibreOffice's own fonts too (Liberation, Carlito, Caladea: Office's fonts' metrics).
        let loFonts = Office.soffice().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("share/fonts/truetype").path }
            .flatMap { FileManager.default.fileExists(atPath: $0) ? "<dir>\($0)</dir>" : nil } ?? ""
        let conf = dir.appendingPathComponent("fonts.conf")
        let xml = """
        <?xml version="1.0"?>
        <!DOCTYPE fontconfig SYSTEM "fonts.dtd">
        <fontconfig>
          <include ignore_missing="yes">/etc/fonts/fonts.conf</include>
          <dir>\(fonts)</dir>
          \(loFonts)
          <cachedir>\(Map.cacheDir().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fontconfig").path)</cachedir>
          <alias binding="strong"><family>sans-serif</family><prefer><family>Inter</family></prefer></alias>
          <alias binding="strong"><family>system-ui</family><prefer><family>Inter</family></prefer></alias>
          <alias binding="strong"><family>monospace</family><prefer><family>DejaVu Sans Mono</family></prefer></alias>
        </fontconfig>
        """
        try? xml.write(to: conf, atomically: true, encoding: .utf8)
        return conf
    }

    /// Photographs `html` (a whole page) laid out `points` wide and high at `scale` pixels
    /// per point. `base` is the folder relative links (Markdown pictures) are read from.
    static func render(_ html: String, points: (Int, Int), pixels: (Int, Int), scale: Double, base: URL? = nil,
                       timeout: Double) -> Result<Canvas, RenderFailure> {
        guard let chrome = chromium() else { return .failure(.missingTool("Chromium (chromium-browser)")) }
        let dir = Scratch.folder()
        var page = withFonts(html)
        if let base { page = "<base href=\"\(base.absoluteString)\">" + page }
        let file = dir.appendingPathComponent("page.html")
        let shot = dir.appendingPathComponent("shot.png")
        guard (try? page.write(to: file, atomically: true, encoding: .utf8)) != nil else { return .failure(.unreadable("can't write a scratch file")) }
        var env: [String: String] = [:]
        #if os(Linux)
        if let conf = fontConfig(in: dir) { env["FONTCONFIG_FILE"] = conf.path }
        #endif
        let args = ["--headless", "--disable-gpu", "--no-sandbox", "--hide-scrollbars", "--no-first-run", "--disable-extensions",
                    "--disable-sync", "--mute-audio", "--allow-file-access-from-files",
                    "--user-data-dir=" + dir.appendingPathComponent("profile").path,
                    "--force-device-scale-factor=\(scale)", "--window-size=\(points.0),\(points.1)",
                    "--virtual-time-budget=4000", "--screenshot=" + shot.path, file.absoluteString]
        if ProcessInfo.processInfo.environment["BLINK_KEEP"] != nil {
            FileHandle.standardError.write(Data("blink render: page in \(file.path)\n".utf8))
        }
        Trace.mark("page written")
        _ = Tools.run(chrome, args, env: env, timeout: timeout + 10, quiet: true)
        Trace.mark("chromium")
        guard let img = Pictures.stbLoad(shot.path) else { return .failure(.unreadable("Chromium didn't draw the page (timed out?)")) }
        let c = Canvas(width: pixels.0, height: pixels.1, fill: (1, 1, 1, 1))
        c.draw(img.width == pixels.0 && img.height == pixels.1 ? img : Pictures.resized(img, pixels.0, pixels.1), x: 0, y: 0)
        return .success(c)
    }
}
