import Foundation

/// PDF pages through poppler: the page's size from pdfinfo, the picture from pdftocairo,
/// on white, as the Mac draws it.
enum PDF {
    /// The page's size in points (after its rotation), and the page count.
    static func pageSize(_ url: URL, page: Int) -> ((Double, Double), Int)? {
        guard let info = Tools.find("pdfinfo"),
              let out = Tools.output(info, ["-f", "\(page)", "-l", "\(page)", url.path]) else { return nil }
        var size: (Double, Double)?, pages = 0, rot = 0
        for line in String(decoding: out, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            if parts[0] == "Pages" { pages = Int(parts[1]) ?? 0 }
            else if parts[0].hasPrefix("Page") && parts[0].hasSuffix("size") {
                let n = parts[1].split(separator: " ").compactMap { Double($0) }
                if n.count >= 2 { size = (n[0], n[1]) }
            } else if parts[0].hasPrefix("Page") && parts[0].hasSuffix("rot") { rot = Int(parts[1]) ?? 0 }
        }
        guard var s = size else { return nil }
        if rot % 180 != 0 { s = (s.1, s.0) }
        return (s, pages)
    }

    /// `fitInside`: the largest size of the page's shape inside this box, instead of the
    /// Mac's rule for PDF pages.
    static func render(_ url: URL, _ o: Options, page: Int? = nil, fitInside: (Int, Int)? = nil) -> Result<Canvas, RenderFailure> {
        guard let cairo = Tools.find("pdftocairo"), Tools.find("pdfinfo") != nil else { return .failure(.missingTool("poppler-utils (pdftocairo, pdfinfo)")) }
        let page = page ?? o.page
        guard let (natural, pages) = pageSize(url, page: 1) else { return .failure(.unreadable("can't read this PDF")) }
        guard page <= max(pages, 1) else { return .failure(.unreadable("has \(pages) page\(pages == 1 ? "" : "s"), not \(page)")) }
        let (nat, _) = page == 1 ? (natural, pages) : (pageSize(url, page: page) ?? (natural, pages))
        var (w, h) = o.size(natural: nat)
        if let box = fitInside {
            let k = min(Double(box.0) / nat.0, Double(box.1) / nat.1)
            (w, h) = (max(1, Int((nat.0 * k).rounded())), max(1, Int((nat.1 * k).rounded())))
        }
        let base = Scratch.folder().appendingPathComponent("page")
        guard Tools.run(cairo, ["-png", "-singlefile", "-f", "\(page)", "-l", "\(page)", "-scale-to-x", "\(w)", "-scale-to-y", "\(h)",
                                url.path, base.path]),
              let img = Pictures.stbLoad(base.path + ".png") else { return .failure(.unreadable("can't draw page \(page) of this PDF")) }
        let c = Canvas(width: w, height: h, fill: (1, 1, 1, 1))
        c.draw(img, x: 0, y: 0)
        return .success(c)
    }
}
