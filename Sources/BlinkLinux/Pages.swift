import Foundation
import BlinkDocs
import BlinkSheets
import BlinkMarkdown

/// HTML pages that look like the Mac's viewers, for Web.render: text (NSTextView), tables
/// (NSTableView), Markdown (the WKWebView page the Mac builds) and email (a header stack
/// over the message's page). Sizes are in points; Chromium draws them at --scale.
enum Pages {
    /// Our own pages hold only escaped text, so a little script may lay them out.
    static func ownPage(_ css: String, _ body: String, script: String = "",
                        policy: String = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; font-src data:") -> String {
        """
        <!DOCTYPE html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(policy)">
        <style>html, body { margin: 0; padding: 0; background: #fff; overflow: hidden; width: 100%; height: 100%; }
        \(css)</style>
        \(body)
        <script>\(script)</script>
        """
    }

    static func json(_ v: Any) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: v)) ?? Data("null".utf8)
        // Safe inside <script>: no "</script>" can close it early.
        return String(decoding: d, as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
    }

    // MARK: Text

    /// A scrolling text view: 13 pt monospaced, wrapped, inset 10 (+5 line padding), and
    /// the legacy vertical scroller AppKit draws in an off-screen window.
    static func text(_ s: String) -> String {
        // Long files: only the start can show.
        let shown = s.count > 200_000 ? String(s.prefix(200_000)) : s
        let css = """
        #t { position: absolute; left: 0; top: 0; right: 15px; padding: 10px 15px; box-sizing: border-box;
             font: 13px/16px \(Web.mono); color: #000; white-space: pre-wrap; overflow-wrap: anywhere; tab-size: 8; }
        #track { position: absolute; top: 0; right: 0; bottom: 0; width: 15px; background: #fafafa;
                 border-left: 1px solid #e8e8e8; border-right: 1px solid #ededed; box-sizing: border-box; }
        #knob { position: absolute; left: 3px; width: 8px; top: 3px; border-radius: 4px; background: #c2c2c2; display: none; }
        """
        let script = """
        const t = document.getElementById('t'), k = document.getElementById('knob'), h = window.innerHeight;
        if (t.scrollHeight > h + 1) { k.style.display = 'block'; k.style.height = Math.max(18, (h - 6) * h / t.scrollHeight) + 'px'; }
        """
        return ownPage(css, "<div id=\"t\">\(htmlEscaped(shown))</div><div id=\"track\"><div id=\"knob\"></div></div>", script: script)
    }

    // MARK: Tables

    /// An NSTableView of rows: row numbers, header, alternating stripes, vertical grid
    /// lines; columns sized to their content (first 500 rows) and capped at 420 pt.
    /// `tabs`: sheet names, shown along the bottom when there are several.
    static func grid(header: [String], rows: [[String]], tabs: [String] = [], viewHeight: Int) -> String {
        let columns = max(header.count, rows.map(\.count).max() ?? 0)
        let header = (0..<columns).map { $0 < header.count ? header[$0] : "Column \($0 + 1)" }
        let visible = max(0, (viewHeight - 28) / 19 + 2)
        let data: [String: Any] = [
            "header": header,
            "sample": Array(rows.prefix(500)),
            "rows": Array(rows.prefix(visible)),
            "count": rows.count,
            "tabs": tabs.count > 1 ? tabs : [],
        ]
        let css = """
        #g { position: absolute; left: 0; top: 0; right: 0; overflow: hidden; }
        .row { position: absolute; left: 0; right: 0; height: 19px; }
        .odd { background: #f4f5f5; }
        .cell { position: absolute; top: 0; height: 19px; line-height: 19px; font: 13px/19px \(Web.mono); color: #000;
                white-space: nowrap; overflow: hidden; text-overflow: ellipsis; box-sizing: border-box; padding: 0 10px 0 11px; }
        .num { text-align: right; padding: 0 11px 0 10px; }
        .rn { color: rgba(0,0,0,.38); text-align: right; padding: 0 11px 0 4px; }
        .head { position: absolute; left: 0; right: 0; top: 0; height: 27px; border-bottom: 1px solid #e5e5e5; background: #fff; }
        .hcell { position: absolute; top: 0; height: 27px; font: 500 11px/27px \(Web.sans); color: #555;
                 white-space: nowrap; overflow: hidden; padding: 0 10px 0 11px; box-sizing: border-box; }
        .vline { position: absolute; top: 0; bottom: 0; width: 1px; background: rgba(0,0,0,.1); }
        #tabs { position: absolute; left: 8px; bottom: 5px; height: 20px; display: flex; border-radius: 6px;
                background: rgba(0,0,0,.06); padding: 1px; font: 11px/18px \(Web.sans); color: #222; }
        #tabs span { padding: 0 10px; border-radius: 5px; }
        #tabs span.on { background: #fff; box-shadow: 0 0 1px rgba(0,0,0,.35); }
        """
        let script = """
        const D = \(json(data));
        const H = window.innerHeight - (D.tabs.length ? 30 : 0), W = window.innerWidth;
        const ctx = document.createElement('canvas').getContext('2d');
        function width(s, font) { ctx.font = font; return ctx.measureText(s).width; }
        const cellFont = "13px \(Web.mono.replacingOccurrences(of: "\"", with: "'"))";
        const boldFont = "bold 13px \(Web.sans.replacingOccurrences(of: "\"", with: "'"))";
        // Column widths as the Mac sizes them: content + 14, at most 420, plus 17 between columns.
        const widths = [Math.min(width(String(D.count), cellFont) + 14, 420) + 17];
        D.header.forEach((h, c) => {
          let w = width(h, boldFont);
          for (const r of D.sample) if (c < r.length) w = Math.max(w, width(r[c], cellFont));
          widths.push(Math.max(Math.min(w + 14, 420), 24) + 17);
        });
        const g = document.getElementById('g'); g.style.height = H + 'px';
        let html = '';
        const esc = s => s.replace(/&/g, '&amp;').replace(/</g, '&lt;');
        const isNum = s => s.trim() !== '' && !isNaN(Number(s.replace(/,/g, '')));
        for (let i = 0; 28 + i * 19 < H; i++) {
          const r = D.rows[i];
          html += `<div class="row${i % 2 ? ' odd' : ''}" style="top:${28 + i * 19}px">`;
          if (r) {
            let x = 0;
            html += `<div class="cell rn" style="left:0;width:${widths[0]}px">${i + 1}</div>`;
            x = widths[0];
            for (let c = 0; c < D.header.length; c++) {
              const v = c < r.length ? r[c] : '';
              html += `<div class="cell${isNum(v) ? ' num' : ''}" style="left:${x}px;width:${widths[c + 1]}px">${esc(v)}</div>`;
              x += widths[c + 1];
            }
          }
          html += '</div>';
        }
        html += '<div class="head">';
        let x = widths[0];
        D.header.forEach((h, c) => { html += `<div class="hcell" style="left:${x}px;width:${widths[c + 1]}px">${esc(h)}</div>`; x += widths[c + 1]; });
        html += '</div>';
        x = 0;
        for (const w of widths) { x += w; html += `<div class="vline" style="left:${x - 1}px"></div>`; }
        g.innerHTML = html;
        if (D.tabs.length) {
          const t = document.getElementById('tabs');
          t.innerHTML = D.tabs.map((n, i) => `<span class="${i ? '' : 'on'}">${esc(n)}</span>`).join('');
        }
        """
        return ownPage(css, "<div id=\"g\"></div><div id=\"tabs\"></div>", script: script)
    }

    static func csv(_ url: URL, viewHeight: Int) -> String {
        var all = parseCSV(readTextFile(url))
        var header: [String] = []
        if all.count > 1 { header = all.removeFirst() }
        return grid(header: header, rows: all, viewHeight: viewHeight)
    }

    static func xlsx(_ url: URL, viewHeight: Int) -> String? {
        guard let wb = XLSXWorkbook(url: url), let first = wb.sheets.first else { return nil }
        let width = first.rows.map(\.count).max() ?? 0
        return grid(header: (0..<width).map(spreadsheetColumnName), rows: first.rows, tabs: wb.sheets.map(\.name), viewHeight: viewHeight)
    }

    // MARK: Markdown

    /// The Mac's page: GitHub-flavoured Markdown with its CSS; pictures beside the file load.
    static func markdown(_ url: URL) -> String {
        lockedDownHTML("<body>" + renderMarkdown(readTextFile(url)) + "</body>", localFiles: true, css: markdownCSS)
    }

    // MARK: Email

    /// The header stack (From, To, Date, Subject; attachments as buttons), a separator,
    /// then the message's own locked-down page in a frame.
    static func email(_ url: URL) -> String {
        let content = EmailContent(MIMEParser.parse((try? Data(contentsOf: url)) ?? Data()))
        var head = ""
        for (name, value) in content.headers {
            let cls = name == "Subject" ? "v subj" : "v"
            head += "<div class=\"h\"><span class=\"n\">\(htmlEscaped(name)):&nbsp; </span><span class=\"\(cls)\">\(htmlEscaped(value))</span></div>"
        }
        var buttons = content.attachments.map { a in
            "<span class=\"b\"><svg viewBox=\"0 0 16 16\"><path d=\"M10.5 4.5 5.4 9.6a1.6 1.6 0 0 0 2.3 2.3l5.4-5.4a3 3 0 0 0-4.3-4.3L3.3 7.7a4.3 4.3 0 0 0 6.1 6.1l4.1-4.1\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.2\" stroke-linecap=\"round\"/></svg>\(htmlEscaped(a.name))&nbsp; (\(byteCount(a.data.count)))</span>"
        }
        if let html = content.html, html.range(of: #"src\s*=\s*["']?https?:"#, options: .regularExpression) != nil {
            buttons.append("<span class=\"b\">Load Remote Images</span>")
        }
        if !buttons.isEmpty { head += "<div class=\"h btns\">" + buttons.joined() + "</div>" }
        // A cid: picture the message doesn't have: WebKit shows nothing, Chromium a broken
        // picture; so it gets no source.
        let page = content.page(allowRemote: false).replacingOccurrences(of: "src=\"cid:", with: "data-cid=\"")
            .replacingOccurrences(of: "src='cid:", with: "data-cid='").replacingOccurrences(of: "src=cid:", with: "data-cid=")
        let srcdoc = Web.withFonts(page).replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        let css = """
        body { display: flex; flex-direction: column; }
        #head { padding: 12px 16px 10px; font-family: \(Web.sans); }
        .h { margin-bottom: 3px; font-size: 12px; line-height: 15px; color: rgba(0,0,0,.85); overflow-wrap: anywhere; }
        .h:last-child { margin-bottom: 0; }
        .n { font-weight: 600; color: rgba(0,0,0,.62); }
        .subj { font-size: 15px; font-weight: 600; line-height: 19px; }
        .btns { display: flex; gap: 6px; margin-top: 1px; }
        .b { display: inline-flex; align-items: center; gap: 3px; font-size: 11px; line-height: 16px; padding: 0 7px 0 5px;
             border-radius: 4px; background: rgba(0,0,0,.06); color: rgba(0,0,0,.85); }
        .b svg { width: 11px; height: 11px; color: rgba(0,0,0,.6); }
        #line { height: 1px; background: rgba(0,0,0,.1); flex: none; }
        iframe { border: 0; flex: 1; width: 100%; display: block; }
        """
        return ownPage(css, "<div id=\"head\">\(head)</div><div id=\"line\"></div><iframe sandbox srcdoc=\"\(srcdoc)\"></iframe>",
                       policy: "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:")
    }

    /// Like ByteCountFormatter (.file): decimal units, "94 bytes", "12 KB", "1.2 MB".
    static func byteCount(_ n: Int) -> String {
        if n == 1 { return "1 byte" }
        if n < 1000 { return "\(n) bytes" }
        let units = ["KB", "MB", "GB", "TB"]
        var v = Double(n) / 1000, i = 0
        while v >= 1000 && i < units.count - 1 { v /= 1000; i += 1 }
        return i == 0 ? "\(Int(v.rounded())) KB" : String(format: "%.1f %@", v, units[i])
    }
}
