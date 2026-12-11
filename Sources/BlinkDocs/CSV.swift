import Foundation

/// RFC 4180 parsing: quoted fields may hold the delimiter, doubled quotes and newlines.
/// The delimiter (comma, semicolon or tab) is whichever is most common in the first line.
package func parseCSV(_ text: String) -> [[String]] {
    let firstLine = text.prefix { $0 != "\n" && $0 != "\r" }
    let delim: Character = [",", ";", "\t"].max { a, b in
        firstLine.filter { $0 == a }.count < firstLine.filter { $0 == b }.count
    } ?? ","

    var rows: [[String]] = []
    var row: [String] = []
    var field = ""
    var inQuotes = false
    var it = text.makeIterator()
    var pending: Character? = nil
    while let c = pending ?? it.next() {
        pending = nil
        if inQuotes {
            if c == "\"" {
                if let n = it.next() {
                    if n == "\"" { field.append("\"") } else { inQuotes = false; pending = n }
                } else { inQuotes = false }
            } else { field.append(c) }
        } else if c == "\"" && field.isEmpty {
            inQuotes = true
        } else if c == delim {
            row.append(field); field = ""
        } else if c == "\n" || c == "\r" || c == "\r\n" {
            row.append(field); field = ""
            rows.append(row); row = []
        } else {
            field.append(c)
        }
    }
    if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
    return rows
}

/// Excel's column letters: 0 → "A", 26 → "AA".
package func spreadsheetColumnName(_ i: Int) -> String {
    var n = i + 1, s = ""
    while n > 0 { n -= 1; s = String(UnicodeScalar(65 + n % 26)!) + s; n /= 26 }
    return s
}
