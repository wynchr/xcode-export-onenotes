import Foundation

/// Image ou fichier joint référencé dans le HTML d'une page.
struct ResourceRef: Hashable {
    let url: String
    let mime: String
    /// Nom d'origine (fichiers joints seulement).
    let name: String?
    let isImage: Bool
}

// MARK: - Particularités du HTML OneNote

enum OneNoteHTML {
    /// Style CSS en ligne : « font-weight:bold;color:red » → ["font-weight": "bold", …].
    static func style(_ node: HTMLNode) -> [String: String] {
        guard let raw = node.attrs["style"], !raw.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for decl in raw.split(separator: ";") {
            let parts = decl.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            result[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                parts[1].trimmingCharacters(in: .whitespaces).lowercased()
        }
        return result
    }

    private static let monospaceFonts = ["consolas", "courier", "menlo", "monaco", "monospace", "lucida console", "source code"]

    static func isMonospace(_ node: HTMLNode) -> Bool {
        guard let family = style(node)["font-family"] else { return false }
        return monospaceFonts.contains { family.contains($0) }
    }

    /// Valeurs de `data-tag` : « to-do », « to-do:completed », « important »…
    static func dataTags(_ node: HTMLNode) -> [String] {
        (node.attrs["data-tag"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// État de la case à cocher, ou `nil` si l'élément n'en porte pas.
    static func todoState(_ node: HTMLNode) -> Bool? {
        guard let tag = dataTags(node).first(where: { $0.hasPrefix("to-do") }) else { return nil }
        return tag.hasSuffix(":completed")
    }

    /// Indicateurs OneNote de la page (sauf les cases à cocher), sans doublon : « important », « question »…
    static func tags(in root: HTMLNode) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func walk(_ n: HTMLNode) {
            for tag in dataTags(n) {
                let name = String(tag.split(separator: ":").first ?? "")
                guard !name.isEmpty, !name.hasPrefix("to-do"), seen.insert(name).inserted else { continue }
                result.append(name)
            }
            n.children.forEach(walk)
        }
        walk(root)
        return result
    }

    static func imageRef(_ node: HTMLNode) -> ResourceRef? {
        // Pleine résolution si disponible, sinon la version affichée.
        if let full = node.attrs["data-fullres-src"], !full.isEmpty {
            return ResourceRef(url: full, mime: node.attrs["data-fullres-src-type"] ?? node.attrs["data-src-type"] ?? "image/png",
                               name: nil, isImage: true)
        }
        guard let src = node.attrs["src"], !src.isEmpty else { return nil }
        return ResourceRef(url: src, mime: node.attrs["data-src-type"] ?? "image/png", name: nil, isImage: true)
    }

    static func objectRef(_ node: HTMLNode) -> ResourceRef? {
        guard let data = node.attrs["data"], !data.isEmpty else { return nil }
        return ResourceRef(url: data, mime: node.attrs["type"] ?? "application/octet-stream",
                           name: node.attrs["data-attachment"], isImage: false)
    }

    /// Images et fichiers joints de la page, dans l'ordre.
    static func resources(in root: HTMLNode) -> [ResourceRef] {
        var result: [ResourceRef] = []
        func walk(_ n: HTMLNode) {
            if n.tag == "img", let r = imageRef(n) { result.append(r) }
            if n.tag == "object", let r = objectRef(n) { result.append(r) }
            n.children.forEach(walk)
        }
        walk(root)
        return result
    }

    /// OneNote place les blocs de texte (« conteneurs ») à des positions absolues :
    /// on les remet dans l'ordre de lecture, de haut en bas puis de gauche à droite.
    static func reorderOutlines(_ root: HTMLNode) {
        guard let body = find("body", in: root) else { return }
        func position(_ n: HTMLNode) -> (Double, Double)? {
            let s = style(n)
            guard s["position"] == "absolute" else { return nil }
            func px(_ v: String?) -> Double { Double((v ?? "").replacingOccurrences(of: "px", with: "")) ?? 0 }
            return (px(s["top"]), px(s["left"]))
        }
        let elements = body.children.filter { !$0.isText }
        guard elements.filter({ position($0) != nil }).count >= 2 else { return }
        let sorted = elements.enumerated().sorted { a, b in
            let pa = position(a.element) ?? (Double(a.offset), 0)
            let pb = position(b.element) ?? (Double(b.offset), 0)
            return pa.0 != pb.0 ? pa.0 < pb.0 : (pa.1 != pb.1 ? pa.1 < pb.1 : a.offset < b.offset)
        }.map(\.element)
        // Une ligne vide entre deux conteneurs.
        body.children = sorted.flatMap { [$0, HTMLNode(tag: "p")] }
    }

    static func find(_ tag: String, in node: HTMLNode) -> HTMLNode? {
        if node.tag == tag { return node }
        for c in node.children { if let f = find(tag, in: c) { return f } }
        return nil
    }
}

// MARK: - Conversion en Markdown

struct OneNoteMarkdown {
    /// Renvoie le chemin relatif d'une ressource enregistrée, ou `nil` si elle ne l'a pas été.
    var resolve: (ResourceRef) -> String? = { _ in nil }

    /// Marqueur interne de saut de ligne (`<br>`), remplacé à la fin selon le contexte.
    private static let br = "\u{E000}"

    func convert(_ html: String) -> String {
        convert(HTMLParser.parse(html))
    }

    func convert(_ root: HTMLNode) -> String {
        OneNoteHTML.reorderOutlines(root)
        var out = Output()
        renderBlocks(root.children, into: &out)
        return out.finish()
    }

    // MARK: Sortie par blocs

    private enum Item {
        case line(String)      // ligne de texte (un paragraphe OneNote)
        case task(String)      // case à cocher : les lignes consécutives forment une liste
        case blank             // ligne vide voulue dans la page
        case block([String])   // titre, liste, tableau, séparateur : entouré de lignes vides
        case code(String)      // ligne de code, regroupée ensuite dans un bloc ```
    }

    private struct Output {
        var items: [Item] = []

        func finish() -> String {
            var merged: [Item] = []
            var code: [String] = []
            func flushCode() {
                guard !code.isEmpty else { return }
                let fence = code.contains { $0.contains("```") } ? "~~~" : "```"
                merged.append(.block([fence] + code + [fence]))
                code = []
            }
            for item in items {
                if case .code(let line) = item { code.append(line) } else { flushCode(); merged.append(item) }
            }
            flushCode()

            var lines: [String] = []
            var needBlank = false
            var lastWasBlock = false
            var lastWasTask = false
            for item in merged {
                switch item {
                case .blank:
                    if !lines.isEmpty { needBlank = true }
                case .line(let s), .task(let s):
                    let isTask: Bool
                    if case .task = item { isTask = true } else { isTask = false }
                    // Une ligne de texte juste après une case à cocher serait lue comme sa suite.
                    let switching = !lines.isEmpty && lastWasTask != isTask
                    if !lines.isEmpty && (needBlank || lastWasBlock || switching) { lines.append("") }
                    lines.append(s)
                    needBlank = false
                    lastWasBlock = false
                    lastWasTask = isTask
                case .block(let block):
                    if !lines.isEmpty { lines.append("") }
                    lines += block
                    needBlank = false
                    lastWasBlock = true
                    lastWasTask = false
                case .code:
                    break
                }
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    private static let blockTags: Set<String> = [
        "div", "p", "body", "html", "section", "article", "blockquote", "center",
        "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "table", "hr", "pre",
    ]

    private func renderBlocks(_ nodes: [HTMLNode], into out: inout Output) {
        var inline: [HTMLNode] = []
        func flush() {
            guard !inline.isEmpty else { return }
            paragraph(renderInline(inline, Ctx()), into: &out)
            inline = []
        }
        for node in nodes {
            guard let tag = node.tag else {
                // Les retours à la ligne du source HTML entre deux blocs ne comptent pas.
                if !inline.isEmpty || !node.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    inline.append(node)
                }
                continue
            }
            switch tag {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                flush()
                var ctx = Ctx()
                ctx.heading = true
                let title = clean(renderInline(node.children, ctx)).replacingOccurrences(of: Self.br, with: " ")
                if !title.isEmpty {
                    let level = Int(String(tag.last!)) ?? 1
                    let box = OneNoteHTML.todoState(node).map { $0 ? "☑ " : "☐ " } ?? ""
                    out.items.append(.block([String(repeating: "#", count: level) + " " + box + title]))
                }
            case "ul", "ol":
                flush()
                let lines = renderList(node, depth: 0)
                if !lines.isEmpty { out.items.append(.block(lines)) }
            case "table":
                flush()
                let lines = renderTable(node)
                if !lines.isEmpty { out.items.append(.block(lines)) }
            case "hr":
                flush()
                out.items.append(.block(["---"]))
            case "pre":
                flush()
                plainText(node).components(separatedBy: "\n").forEach { out.items.append(.code($0)) }
            case "head", "style", "script", "title", "meta":
                continue
            case let t where Self.blockTags.contains(t):
                flush()
                renderContainer(node, into: &out)
            default:
                inline.append(node)
            }
        }
        flush()
    }

    /// Un `<p>` est une ligne ; un `<div>` (conteneur OneNote) regroupe des blocs.
    private func renderContainer(_ node: HTMLNode, into out: inout Output) {
        if let done = OneNoteHTML.todoState(node) {
            let text = clean(renderInline(node.children, Ctx()))
                .replacingOccurrences(of: Self.br, with: "  \n      ")
            out.items.append(.task((done ? "- [x] " : "- [ ] ") + text))
            return
        }
        let hasBlockChild = node.children.contains { $0.tag.map(Self.blockTags.contains) ?? false }
        if hasBlockChild {
            renderBlocks(node.children, into: &out)
        } else if isCodeLine(node) {
            var text = plainText(node)
            while text.hasSuffix("\n") { text.removeLast() }
            text.components(separatedBy: "\n").forEach { out.items.append(.code($0)) }
        } else if node.tag == "blockquote" {
            let text = clean(renderInline(node.children, Ctx()))
            if !text.isEmpty { out.items.append(.block(text.components(separatedBy: Self.br).map { "> " + $0 })) }
        } else {
            paragraph(renderInline(node.children, Ctx()), into: &out)
        }
    }

    private func paragraph(_ raw: String, into out: inout Output) {
        let s = clean(raw)
        if s.isEmpty {
            out.items.append(.blank)
        } else {
            out.items.append(.line(s.replacingOccurrences(of: Self.br, with: "  \n")))
        }
    }

    // MARK: Lignes de code

    private static func isCodeTag(_ n: HTMLNode) -> Bool {
        switch n.tag {
        case "tt", "code", "pre", "kbd", "samp": return true
        case nil: return false
        default: return OneNoteHTML.isMonospace(n)
        }
    }

    /// Vrai si tout le texte visible du paragraphe est en police à chasse fixe (Consolas…).
    private func isCodeLine(_ node: HTMLNode) -> Bool {
        var sawText = false
        var allCode = true
        func walk(_ n: HTMLNode, _ inCode: Bool) {
            if n.isText {
                if !n.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sawText = true
                    if !inCode { allCode = false }
                }
                return
            }
            if n.tag == "img" || n.tag == "object" { allCode = false }
            let code = inCode || Self.isCodeTag(n)
            n.children.forEach { walk($0, code) }
        }
        walk(node, false)
        return sawText && allCode
    }

    private func plainText(_ node: HTMLNode) -> String {
        if node.isText { return node.text }
        if node.tag == "br" { return "\n" }
        let inner = node.children.map(plainText).joined()
        if node.tag == "div" || node.tag == "p" { return inner.hasSuffix("\n") ? inner : inner + "\n" }
        return inner
    }

    // MARK: En ligne

    private struct Ctx {
        var heading = false
        var bold = false
        var italic = false
        var strike = false
        var highlight = false
        var code = false
    }

    private func renderInline(_ nodes: [HTMLNode], _ ctx: Ctx) -> String {
        nodes.map { renderInline($0, ctx) }.joined()
    }

    private func renderInline(_ node: HTMLNode, _ ctx: Ctx) -> String {
        guard let tag = node.tag else {
            if ctx.code { return node.text.replacingOccurrences(of: "\n", with: " ") }
            // Comme en HTML, une suite d'espaces, tabulations et retours compte pour une espace.
            let text = node.text.replacingOccurrences(of: "[ \t\n\r]+", with: " ", options: .regularExpression)
            return escape(text)
        }
        switch tag {
        case "br":
            return Self.br
        case "b", "strong":
            return styled(node, ctx, bold: true)
        case "i", "em", "cite":
            return styled(node, ctx, italic: true)
        case "s", "strike", "del":
            return styled(node, ctx, strike: true)
        case "a":
            let href = node.attrs["href"] ?? ""
            let text = renderInline(node.children, ctx).replacingOccurrences(of: Self.br, with: " ")
            if href.isEmpty || ctx.code { return text }
            let label = text.trimmingCharacters(in: .whitespaces)
            if label.isEmpty || label == href { return "<\(href)>" }
            return "[\(label)](\(escapeURL(href)))"
        case "img":
            return image(node)
        case "object":
            return attachment(node)
        case "iframe":
            // Vidéo ou contenu intégré : on garde le lien d'origine.
            let src = node.attrs["data-original-src"] ?? node.attrs["src"] ?? ""
            return src.isEmpty ? "" : "<\(src)>"
        case "p", "div", "li", "tr":
            return styled(node, ctx) + Self.br
        case "td", "th":
            return renderInline(node.children, ctx) + " "
        case "style", "script", "head", "title", "meta":
            return ""
        default:
            return styled(node, ctx)
        }
    }

    /// Mise en forme venant de la balise (`<b>`…) ou du style en ligne (`<span style="font-weight:bold">`).
    private func styled(_ node: HTMLNode, _ ctx: Ctx, bold: Bool = false, italic: Bool = false, strike: Bool = false) -> String {
        let s = OneNoteHTML.style(node)
        let weight = s["font-weight"] ?? ""
        let wantsBold = bold || weight == "bold" || (Int(weight) ?? 400) >= 600
        let wantsItalic = italic || s["font-style"] == "italic"
        let wantsStrike = strike || (s["text-decoration"] ?? "").contains("line-through")
        let background = s["background-color"] ?? ""
        let wantsHighlight = !background.isEmpty
            && !["white", "#ffffff", "#fff", "transparent", "window", "inherit"].contains(background)
        let wantsCode = OneNoteHTML.isMonospace(node) && node.tag != "p" && node.tag != "div"

        if ctx.code { return renderInline(node.children, ctx) }
        var c = ctx
        if wantsCode && !ctx.heading {
            c.code = true
            return codeSpan(renderInline(node.children, c))
        }
        var markers: [String] = []
        if wantsBold && !c.bold && !c.heading { c.bold = true; markers.append("**") }
        if wantsItalic && !c.italic { c.italic = true; markers.append("*") }
        if wantsStrike && !c.strike { c.strike = true; markers.append("~~") }
        if wantsHighlight && !c.highlight { c.highlight = true; markers.append("==") }
        var text = renderInline(node.children, c)
        for m in markers.reversed() { text = wrap(text, m) }
        return text
    }

    private func image(_ node: HTMLNode) -> String {
        guard let ref = OneNoteHTML.imageRef(node) else { return "" }
        if let path = resolve(ref) { return "![](\(path))" }
        // Lien externe : on le garde ; ressource Graph non téléchargée : rien d'utilisable.
        if ref.url.hasPrefix("http") && !GraphClient.isGraphURL(ref.url) { return "![](\(escapeURL(ref.url)))" }
        return "*(image non exportée)*"
    }

    private func attachment(_ node: HTMLNode) -> String {
        guard let ref = OneNoteHTML.objectRef(node) else { return "" }
        let name = ref.name ?? "fichier joint"
        if let path = resolve(ref) { return "[📎 \(name)](\(path))" }
        return "📎 \(name) *(non exporté)*"
    }

    /// Place le marqueur autour du texte, en laissant les espaces à l'extérieur
    /// (sinon `** gras**` n'est pas reconnu) et en coupant aux sauts de ligne.
    private func wrap(_ s: String, _ marker: String) -> String {
        s.components(separatedBy: Self.br).map { segment -> String in
            let lead = segment.prefix { $0.isWhitespace }
            let rest = segment.dropFirst(lead.count)
            let trailCount = rest.reversed().prefix { $0.isWhitespace }.count
            let core = rest.dropLast(trailCount)
            // Rien à mettre en forme, ou seulement une image : pas de marqueur.
            if core.isEmpty || (core.hasPrefix("![") && core.hasSuffix(")") && !core.dropFirst(2).contains("![")) {
                return segment
            }
            return String(lead) + marker + core + marker + String(rest.suffix(trailCount))
        }.joined(separator: Self.br)
    }

    private func codeSpan(_ s: String) -> String {
        s.components(separatedBy: Self.br).map { segment -> String in
            let lead = segment.prefix { $0 == " " }
            let core = segment.dropFirst(lead.count)
            guard !core.trimmingCharacters(in: .whitespaces).isEmpty else { return segment }
            return core.contains("`") ? "\(lead)`` \(core) ``" : "\(lead)`\(core)`"
        }.joined(separator: Self.br)
    }

    /// Échappe seulement ce qui serait pris pour du HTML (`<balise`).
    private func escape(_ s: String) -> String {
        guard s.contains("<") else { return s }
        var out = ""
        let chars = Array(s)
        for (i, c) in chars.enumerated() {
            if c == "<", i + 1 < chars.count, chars[i + 1].isLetter || chars[i + 1] == "/" || chars[i + 1] == "!" {
                out += "\\<"
            } else {
                out.append(c)
            }
        }
        return out
    }

    private func escapeURL(_ url: String) -> String {
        url.replacingOccurrences(of: " ", with: "%20")
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
    }

    /// Retire espaces et sauts de ligne en début et fin, et fusionne `**a****b**`.
    private func clean(_ s: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: Self.br))
        // Pas d'espaces autour d'un saut de ligne (images séparées par <br> notamment).
        return s.trimmingCharacters(in: trimSet)
            .replacingOccurrences(of: "[ \t]*\u{E000}[ \t]*", with: Self.br, options: .regularExpression)
            .replacingOccurrences(of: "****", with: "")
            .replacingOccurrences(of: "====", with: "")
    }

    // MARK: Listes

    private func renderList(_ list: HTMLNode, depth: Int) -> [String] {
        let ordered = list.tag == "ol"
        let indent = String(repeating: "    ", count: depth)
        var lines: [String] = []
        var number = 1
        for child in list.children {
            guard let tag = child.tag else { continue }
            if tag == "ul" || tag == "ol" {
                lines += renderList(child, depth: depth + 1)
                continue
            }
            var inlineNodes: [HTMLNode] = []
            var nested: [String] = []
            for c in child.children {
                if c.tag == "ul" || c.tag == "ol" {
                    nested += renderList(c, depth: depth + 1)
                } else {
                    inlineNodes.append(c)
                }
            }
            let text = clean(styled(HTMLNode.wrapping(child, inlineNodes), Ctx()))
                .replacingOccurrences(of: Self.br, with: "  \n" + indent + "    ")
            // Case à cocher sur le <li> ou sur le <p> qu'il contient.
            let done = OneNoteHTML.todoState(child)
                ?? inlineNodes.lazy.filter { $0.tag == "p" }.compactMap(OneNoteHTML.todoState).first
            if !text.isEmpty {
                let marker: String
                if let done { marker = done ? "- [x] " : "- [ ] " }
                else if ordered { marker = "\(number). " }
                else { marker = "- " }
                lines.append(indent + marker + text)
                number += 1
            }
            lines += nested
        }
        return lines
    }

    // MARK: Tableaux

    private func renderTable(_ table: HTMLNode) -> [String] {
        var rows: [[String]] = []
        func collect(_ node: HTMLNode) {
            for c in node.children {
                if c.tag == "tr" {
                    rows.append(c.children.filter { $0.tag == "td" || $0.tag == "th" }.map(cell))
                } else if !c.isText && c.tag != "table" {
                    collect(c)
                }
            }
        }
        collect(table)
        let columns = rows.map(\.count).max() ?? 0
        guard columns > 0 else { return [] }
        rows = rows.map { $0 + Array(repeating: "", count: columns - $0.count) }
        func line(_ r: [String]) -> String { "| " + r.joined(separator: " | ") + " |" }
        return [line(rows[0]), "|" + String(repeating: " --- |", count: columns)] + rows.dropFirst().map(line)
    }

    private func cell(_ node: HTMLNode) -> String {
        clean(renderInline(node.children, Ctx()))
            .replacingOccurrences(of: Self.br, with: "<br>")
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

private extension HTMLNode {
    /// Copie d'un élément avec d'autres enfants (garde balise et attributs, donc le style).
    static func wrapping(_ node: HTMLNode, _ children: [HTMLNode]) -> HTMLNode {
        let copy = HTMLNode(tag: "span")
        copy.attrs = node.attrs
        copy.children = children
        return copy
    }
}
