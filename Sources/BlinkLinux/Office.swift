import Foundation

/// Word, PowerPoint, Excel (.xls), Numbers, Keynote and Pages files through LibreOffice
/// (headless soffice). Word documents become HTML laid out like the Mac's text view; the
/// rest become PDF, whose first page (or --page) stands in for the Mac's Quick Look
/// thumbnail.
enum Office {
    /// soffice: BLINK_SOFFICE, on the PATH, beside blink (../libreoffice, as the README
    /// installs it), or a standard LibreOffice install.
    static func soffice() -> String? {
        if let p = Tools.find("soffice") ?? Tools.find("libreoffice") { return p }
        var places = [Resources.exeDir.deletingLastPathComponent().appendingPathComponent("libreoffice/program/soffice").path,
                      "/usr/lib/libreoffice/program/soffice",
                      "/Applications/LibreOffice.app/Contents/MacOS/soffice"]
        if let opt = try? FileManager.default.contentsOfDirectory(atPath: "/opt") {
            places += opt.filter { $0.hasPrefix("libreoffice") }.sorted().reversed().map { "/opt/\($0)/program/soffice" }
        }
        return places.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// A LibreOffice profile: making one takes a second, so the first is kept (in the cache)
    /// and each run starts from a copy of it (two runs at once can't share one).
    static func profile(in dir: URL) -> (URL, () -> Void) {
        let kept = Map.cacheDir().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lo-profile")
        let mine = dir.appendingPathComponent("lo-profile")
        if FileManager.default.fileExists(atPath: kept.path) { try? FileManager.default.copyItem(at: kept, to: mine) }
        return (mine, {
            guard !FileManager.default.fileExists(atPath: kept.path) else { return }
            try? FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: mine, to: kept)
        })
    }

    /// Converts the file with LibreOffice's `--convert-to target`; the converted file.
    static func convert(_ url: URL, to target: String, ext: String, timeout: Double) -> Result<URL, RenderFailure> {
        guard let exe = soffice() else { return .failure(.missingTool("LibreOffice (soffice)")) }
        let dir = Scratch.folder()
        let out = dir.appendingPathComponent("out")
        let (prof, keep) = profile(in: dir)
        var env: [String: String] = [:]
        if let conf = Web.fontConfig(in: dir) { env["FONTCONFIG_FILE"] = conf.path }
        Trace.mark("office set up")
        _ = Tools.run(exe, ["--headless", "--norestore", "--nologo", "--nodefault", "--nolockcheck",
                            "-env:UserInstallation=" + prof.absoluteString, "--convert-to", target, "--outdir", out.path, url.path],
                      env: env, timeout: timeout + 20, quiet: true)
        Trace.mark("soffice")
        keep()
        let result = out.appendingPathComponent(url.deletingPathExtension().lastPathComponent + "." + ext)
        guard FileManager.default.fileExists(atPath: result.path) else {
            return .failure(.unreadable("LibreOffice couldn't open it (or took longer than --timeout)"))
        }
        return .success(result)
    }

    /// The Mac's Word view: the document reflowed on white, inset 48 x 40 pt (+5 line padding).
    static func word(_ url: URL, _ o: Options) -> Result<Canvas, RenderFailure> {
        switch convert(url, to: "html", ext: "html", timeout: o.timeout) {
        case .failure(let f): return .failure(f)
        case .success(let html):
            guard var page = try? String(contentsOf: html, encoding: .utf8) else { return .failure(.unreadable("can't read LibreOffice's page")) }
            let head = """
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src file: data:; style-src 'unsafe-inline'; font-src data:">
            <style>
            /* The Mac sets a 12 pt font 12 points high; CSS makes 12pt 16px: zoom 3/4 (insets in zoomed px).
               Its import keeps the space after paragraphs but not the extra line height. */
            html { background: #fff; overflow: hidden; zoom: 0.75; }
            body { margin: 53.33px 70.67px !important; padding: 0 !important; }
            p, li { line-height: normal !important; }
            li p, td p, th p { margin-top: 0 !important; margin-bottom: 0 !important; }
            </style>
            """
            if let r = page.range(of: "<head>", options: .caseInsensitive) { page.insert(contentsOf: head, at: r.upperBound) }
            else { page = head + page }
            let px = o.size(natural: nil)
            return Web.render(page, points: o.points(px), pixels: px, scale: o.scale,
                              base: html.deletingLastPathComponent(), timeout: o.timeout)
        }
    }

    /// Presentations, .xls, Numbers, Keynote, Pages: a page of the PDF, fitted inside the
    /// canvas as Quick Look fits its thumbnail.
    static func thumbnail(_ url: URL, _ o: Options) -> Result<Canvas, RenderFailure> {
        switch convert(url, to: "pdf", ext: "pdf", timeout: o.timeout) {
        case .failure(let f): return .failure(f)
        case .success(let pdf): return PDF.render(pdf, o, fitInside: o.size(natural: nil))
        }
    }
}
