import Foundation

/// Builds a page that can't reach the network unless asked: the CSP meta is
/// prepended to the email's own HTML, and the HTML parser hoists it into <head>.
package func lockedDownHTML(_ body: String, allowRemoteImages: Bool = false, localFiles: Bool = false, css: String = "") -> String {
    var img = "data:"
    if localFiles { img += " file:" }
    if allowRemoteImages { img += " https: http:" }
    let csp = "default-src 'none'; img-src \(img); style-src 'unsafe-inline' data:\(allowRemoteImages ? " https: http:" : ""); font-src data:"
    return """
    <meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="\(csp)">
    <style>\(css)</style>
    \(body)
    """
}

extension EmailContent {
    /// The message as a locked-down page: its HTML (with cid: pictures inlined) or its
    /// plain text, plus inline pictures the HTML doesn't show. Headers are not included.
    package func page(allowRemote: Bool, extraCSS: String = "") -> String {
        let content = self
        var body: String
        if var html = content.html {
            for (cid, part) in content.inline {
                html = html.replacingOccurrences(of: "cid:" + cid,
                                                 with: "data:\(part.type);base64,\(part.data.base64EncodedString())")
            }
            body = html
        } else {
            let escaped = (content.plain ?? "")
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            body = "<pre>\(escaped)</pre>"
        }
        // Inline images that the HTML doesn't reference (common with plain-text mail).
        for (cid, part) in content.inline where part.type.hasPrefix("image/") && !(content.html ?? "").contains("cid:" + cid) {
            body += "<p><img src=\"data:\(part.type);base64,\(part.data.base64EncodedString())\"></p>"
        }
        let css = """
        :root { color-scheme: light dark; }
        body { font: 14px -apple-system, sans-serif; margin: 16px; word-wrap: break-word; }
        pre { white-space: pre-wrap; font: 13px ui-monospace, Menlo, monospace; }
        img { max-width: 100%; height: auto; }
        """
        return lockedDownHTML(body, allowRemoteImages: allowRemote, css: css + extraCSS)
    }
}

/// HTML-escapes text.
package func htmlEscaped(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

/// Reads text in whatever encoding it is in: UTF-8 first, then whatever Foundation
/// detects, then Latin-1 (which never fails).
package func readTextFile(_ url: URL) -> String {
    guard let data = try? Data(contentsOf: url) else { return "" }
    if let s = String(data: data, encoding: .utf8) { return s }
    var enc = String.Encoding.utf8
    if let s = try? String(contentsOf: url, usedEncoding: &enc) { return s }
    return String(data: data, encoding: .isoLatin1) ?? ""
}
