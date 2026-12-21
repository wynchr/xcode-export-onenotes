import Foundation

// MARK: - Arbre HTML minimal

final class HTMLNode {
    /// `nil` pour un nœud texte.
    let tag: String?
    var text = ""
    var attrs: [String: String] = [:]
    var children: [HTMLNode] = []

    init(tag: String?) { self.tag = tag }
    var isText: Bool { tag == nil }
}

/// Analyseur tolérant, suffisant pour le HTML (simple et bien formé) que renvoie OneNote.
enum HTMLParser {
    private static let voidTags: Set<String> = [
        "br", "hr", "img", "meta", "link", "input", "col", "wbr", "area", "base", "source",
    ]

    static func parse(_ html: String) -> HTMLNode {
        let b = Array(html.utf8)
        let n = b.count
        let root = HTMLNode(tag: "#root")
        var stack: [HTMLNode] = [root]
        var i = 0

        func append(_ node: HTMLNode) { stack[stack.count - 1].children.append(node) }
        func string(_ s: Int, _ e: Int) -> String { String(decoding: b[s..<e], as: UTF8.self) }
        func isLetter(_ c: UInt8) -> Bool { (c >= 97 && c <= 122) || (c >= 65 && c <= 90) }
        func isNameByte(_ c: UInt8) -> Bool { isLetter(c) || (c >= 48 && c <= 57) || c == 45 || c == 58 || c == 95 }
        func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 12 }

        while i < n {
            if b[i] == 60 /* < */ && i + 1 < n {
                let next = b[i + 1]
                // Commentaire <!-- … -->
                if next == 33 && i + 3 < n && b[i + 2] == 45 && b[i + 3] == 45 {
                    var j = i + 4
                    while j + 2 < n && !(b[j] == 45 && b[j + 1] == 45 && b[j + 2] == 62) { j += 1 }
                    i = min(n, j + 3)
                    continue
                }
                // <!DOCTYPE …>, <?xml …?>
                if next == 33 || next == 63 {
                    while i < n && b[i] != 62 { i += 1 }
                    i += 1
                    continue
                }
                // Balise fermante
                if next == 47 {
                    var j = i + 2
                    let s = j
                    while j < n && isNameByte(b[j]) { j += 1 }
                    let name = string(s, j).lowercased()
                    while j < n && b[j] != 62 { j += 1 }
                    i = j + 1
                    if let idx = stack.lastIndex(where: { $0.tag == name }), idx > 0 {
                        stack.removeSubrange(idx...)
                    }
                    continue
                }
                // Balise ouvrante
                if isLetter(next) {
                    var j = i + 1
                    let s = j
                    while j < n && isNameByte(b[j]) { j += 1 }
                    let node = HTMLNode(tag: string(s, j).lowercased())
                    var selfClosing = false
                    while j < n {
                        while j < n && isSpace(b[j]) { j += 1 }
                        if j >= n { break }
                        if b[j] == 62 { j += 1; break }
                        if b[j] == 47 {
                            if j + 1 < n && b[j + 1] == 62 { selfClosing = true; j += 2; break }
                            j += 1
                            continue
                        }
                        let nameStart = j
                        while j < n && !isSpace(b[j]) && b[j] != 61 && b[j] != 62
                            && !(b[j] == 47 && j + 1 < n && b[j + 1] == 62) { j += 1 }
                        if j == nameStart { j += 1; continue }
                        let attrName = string(nameStart, j).lowercased()
                        while j < n && isSpace(b[j]) { j += 1 }
                        var value = ""
                        if j < n && b[j] == 61 /* = */ {
                            j += 1
                            while j < n && isSpace(b[j]) { j += 1 }
                            if j < n && (b[j] == 34 || b[j] == 39) {
                                let quote = b[j]
                                j += 1
                                let vs = j
                                while j < n && b[j] != quote { j += 1 }
                                value = string(vs, j)
                                j += 1
                            } else {
                                let vs = j
                                while j < n && !isSpace(b[j]) && b[j] != 62 { j += 1 }
                                value = string(vs, j)
                            }
                        }
                        node.attrs[attrName] = decodeEntities(value)
                    }
                    i = j
                    append(node)
                    if !selfClosing && !voidTags.contains(node.tag!) { stack.append(node) }
                    continue
                }
            }
            // Texte jusqu'au prochain '<'
            var j = i + 1
            while j < n && b[j] != 60 { j += 1 }
            let t = HTMLNode(tag: nil)
            t.text = decodeEntities(string(i, j))
            append(t)
            i = j
        }
        return root
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "laquo": "«", "raquo": "»",
        "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“", "euro": "€", "copy": "©",
    ]

    private static let legacyEntities = ["amp", "lt", "gt", "quot", "nbsp"]

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        out.reserveCapacity(s.count)
        var idx = s.startIndex
        while idx < s.endIndex {
            let c = s[idx]
            if c == "&" {
                if let semi = s[idx...].prefix(12).firstIndex(of: ";"),
                   let resolved = resolve(String(s[s.index(after: idx)..<semi])) {
                    out += resolved
                    idx = s.index(after: semi)
                    continue
                }
                // Entités anciennes parfois écrites sans point-virgule (« &amp », « &quot »).
                let rest = s[s.index(after: idx)...]
                if let name = legacyEntities.first(where: { rest.hasPrefix($0) }) {
                    out += namedEntities[name]!
                    idx = s.index(idx, offsetBy: name.count + 1)
                    continue
                }
            }
            out.append(c)
            idx = s.index(after: idx)
        }
        return out
    }

    private static func resolve(_ entity: String) -> String? {
        if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
            guard let v = UInt32(entity.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) else { return nil }
            return u == "\u{A0}" ? " " : String(Character(u))
        }
        if entity.hasPrefix("#") {
            guard let v = UInt32(entity.dropFirst()), let u = Unicode.Scalar(v) else { return nil }
            return u == "\u{A0}" ? " " : String(Character(u))
        }
        return namedEntities[entity]
    }
}
