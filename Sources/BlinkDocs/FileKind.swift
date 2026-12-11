import Foundation

/// What kind of file this is, for picking a viewer (Mac) or a renderer (blink render on Linux).
package enum FileKind {
    case image, pdf, csv, xlsx, word, email, spreadsheet, gpx, video, audio, text, markdown, model

    /// Decided from the extension first; files with no (or an unknown) extension
    /// are sniffed, which is how John's extensionless `…_GPX` downloads open.
    package static func of(_ url: URL) -> FileKind {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "gif", "tif", "tiff", "avif", "heic", "heif", "webp", "bmp", "ico", "icns":
            return .image
        case "pdf": return .pdf
        case "csv", "tsv": return .csv
        case "eml", "emlx": return .email
        case "xlsx": return .xlsx
        case "rtf", "doc", "docx": return .word
        case "xls", "numbers", "pptx", "ppt", "key", "pages": return .spreadsheet
        case "gpx": return .gpx
        case "mp4", "mov", "m4v": return .video
        case "m4a", "mp3", "wav", "aac", "aiff", "aif", "aifc", "flac", "caf", "m4b", "m4r", "ogg", "oga", "opus",
             "mp2", "ac3", "eac3", "amr", "au", "snd", "w64":
            return .audio
        case "md", "markdown", "mdown": return .markdown
        case "stl", "3mf", "step", "p21": return .model
        case "obj": return isText(url) ? .model : .text
        case "stp": return isSTEP(url) ? .model : .text
        case "txt", "text", "log", "adp", "tcl", "js", "json", "xml", "sh", "py", "css": return .text
        default: return sniff(url)
        }
    }

    /// .obj is a Wavefront model when it's text; compiled Windows object files share the name.
    private static func isText(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        return !((try? fh.read(upToCount: 512)) ?? Data()).contains(0)
    }

    /// .stp is STEP, but also SystemTap scripts: STEP files start "ISO-10303-21".
    private static func isSTEP(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        return String(decoding: (try? fh.read(upToCount: 64)) ?? Data(), as: UTF8.self).hasPrefix("ISO-10303-21")
    }

    private static func sniff(_ url: URL) -> FileKind {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return .text }
        defer { try? fh.close() }
        let head = (try? fh.read(upToCount: 1024)) ?? Data()
        let bytes = [UInt8](head)
        func starts(_ sig: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + sig.count && Array(bytes[offset..<offset + sig.count]) == sig
        }
        if starts([0xFF, 0xD8, 0xFF]) || starts([0x89, 0x50, 0x4E, 0x47]) || starts(Array("GIF8".utf8))
            || starts(Array("II*".utf8)) || starts(Array("MM".utf8) + [0, 42]) { return .image }
        if starts(Array("ftypavif".utf8), at: 4) || starts(Array("ftypheic".utf8), at: 4) { return .image }
        if starts(Array("ftyp".utf8), at: 4) { return .video }
        if starts(Array("%PDF".utf8)) { return .pdf }
        if starts([0x50, 0x4B, 0x03, 0x04]) { return .spreadsheet }  // zip: Office documents
        let text = String(decoding: head, as: UTF8.self)
        if text.contains("<gpx") { return .gpx }
        if text.hasPrefix("ISO-10303-21") { return .model }
        return .text
    }
}
