import Foundation
import UniformTypeIdentifiers

struct ExportOptions {
    var destination: URL
    var overwrite = true
    var frontMatter = true
    var setFileDates = true
}

/// Une section OneNote à exporter : ses pages vont dans `destination/path…`.
struct ExportJob {
    let sectionID: String
    /// Carnet, groupes de sections, section.
    let path: [String]
}

struct ExportSummary {
    var written = 0
    var skipped = 0
    var failed = 0
    var attachments = 0
    var folders = 0

    var description: String {
        var parts = ["\(written) page(s) exportée(s)", "\(attachments) image(s) et fichier(s) joint(s)"]
        if folders > 0 { parts.append("\(folders) page(s) avec sous-pages rangée(s) en dossier") }
        if skipped > 0 { parts.append("\(skipped) déjà présente(s), ignorée(s)") }
        if failed > 0 { parts.append("\(failed) en échec") }
        return parts.joined(separator: " · ")
    }
}

final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// Exporte des sections OneNote en fichiers Markdown.
final class Exporter {
    let graph: GraphClient
    let options: ExportOptions
    let cancel: CancelToken
    let log: (String) -> Void
    /// (pages traitées, total) ; le total n'est connu qu'après la liste des pages.
    let progress: (Int, Int) -> Void

    init(graph: GraphClient, options: ExportOptions, cancel: CancelToken = CancelToken(),
         log: @escaping (String) -> Void, progress: @escaping (Int, Int) -> Void = { _, _ in }) {
        self.graph = graph
        self.options = options
        self.cancel = cancel
        self.log = log
        self.progress = progress
    }

    private let fm = FileManager.default
    private var summary = ExportSummary()
    /// Noms déjà pris dans chaque dossier `_attachments` (un par bloc-notes).
    private var usedAttachmentNames: [String: Set<String>] = [:]
    private var usedNamesByDir: [String: Set<String>] = [:]
    /// `_attachments` est dans le dossier du bloc-notes : Destination/Bloc-notes/_attachments.
    private func attachmentsDir(notebook: String) -> URL {
        options.destination
            .appendingPathComponent(FileNames.sanitize(notebook), isDirectory: true)
            .appendingPathComponent("_attachments", isDirectory: true)
    }

    func run(_ jobs: [ExportJob]) async -> ExportSummary {
        summary = ExportSummary()

        // 1. Liste des pages de chaque section, pour connaître le total.
        var work: [(ExportJob, [OneNotePage])] = []
        for job in jobs {
            if cancel.isCancelled { break }
            do {
                work.append((job, try await graph.pages(section: job.sectionID)))
            } catch {
                log("⚠️ \(job.path.joined(separator: " / ")) : \(error.localizedDescription)")
                summary.failed += 1
            }
        }
        let total = work.reduce(0) { $0 + $1.1.count }
        var processed = 0
        progress(0, total)

        // 2. Contenu des pages.
        for (job, pages) in work {
            if cancel.isCancelled { break }
            let sectionDir = Self.directory(options.destination, job.path)
            log("📁 " + job.path.joined(separator: " / "))
            do {
                try fm.createDirectory(at: sectionDir, withIntermediateDirectories: true)
            } catch {
                log("   ⚠️ dossier impossible à créer : \(error.localizedDescription)")
                summary.failed += pages.count
                continue
            }

            // Une page qui a des sous-pages devient un dossier (sans fichier .md) ;
            // seules les pages du dernier niveau deviennent des fichiers.
            var parents: [(level: Int, name: String)] = []
            for (index, page) in pages.enumerated() {
                if cancel.isCancelled { break }
                defer { processed += 1; progress(processed, total) }

                let level = page.level ?? 0
                while let last = parents.last, last.level >= level { parents.removeLast() }
                let subpath = parents.map(\.name)
                let dir = Self.directory(sectionDir, subpath)
                let title = (page.title ?? "").trimmed
                var used = usedNamesByDir[dir.path] ?? []
                let base = FileNames.unique(FileNames.sanitize(title.isEmpty ? "Sans titre" : title), used: &used)
                usedNamesByDir[dir.path] = used
                parents.append((level, base))

                // Page avec sous-pages : un dossier à son nom, et son propre contenu
                // dans un fichier du même nom à l'intérieur (s'il n'est pas vide).
                let hasSubpages = index + 1 < pages.count && (pages[index + 1].level ?? 0) > level
                var fileDir = dir
                var fileSubpath = subpath
                if hasSubpages {
                    fileDir = dir.appendingPathComponent(base, isDirectory: true)
                    fileSubpath.append(base)
                    var inner = usedNamesByDir[fileDir.path] ?? []
                    _ = FileNames.unique(base, used: &inner)
                    usedNamesByDir[fileDir.path] = inner
                    summary.folders += 1
                }

                let file = fileDir.appendingPathComponent(base + ".md")
                let shown = (fileSubpath + [base]).joined(separator: "/") + ".md"
                if !options.overwrite && fm.fileExists(atPath: file.path) {
                    summary.skipped += 1
                    continue
                }
                do {
                    try fm.createDirectory(at: fileDir, withIntermediateDirectories: true)
                    let written = try await export(page, title: title, base: base, to: file,
                                                   depth: job.path.count + fileSubpath.count, path: job.path,
                                                   skipIfEmpty: hasSubpages)
                    if written {
                        summary.written += 1
                        log("   ✓ " + shown)
                    } else {
                        log("   📂 " + fileSubpath.joined(separator: "/") + "/ (page sans contenu propre)")
                    }
                } catch {
                    summary.failed += 1
                    log("   ⚠️ \(title.isEmpty ? "Sans titre" : title) : \(error.localizedDescription)")
                }
            }
        }

        if cancel.isCancelled { log("⏹ Export annulé.") }
        if options.frontMatter {
            switch ObsidianVault.declareDateProperties(near: options.destination) {
            case .updated(let file): log("🗓 Obsidian : created et modified déclarées comme dates dans \(file.path)")
            case .alreadySet: break
            case .noVault: log("ℹ️ Pas de coffre Obsidian dans la destination : type des dates non déclaré.")
            case .failed(let message): log("⚠️ Obsidian : \(message)")
            }
        }
        return summary
    }

    private func export(_ page: OneNotePage, title: String, base: String, to file: URL,
                        depth: Int, path: [String], skipIfEmpty: Bool = false) async throws -> Bool {
        let root = HTMLParser.parse(try await graph.content(page: page.id))

        // Images et fichiers joints, téléchargés avant la conversion.
        var saved: [String: String] = [:]
        var index = 0
        // Lien relatif depuis le dossier de la page jusqu'au dossier du bloc-notes (path[0]).
        let toNotebook = String(repeating: "../", count: max(0, depth - 1))
        let attachments = attachmentsDir(notebook: path.first ?? "")
        for ref in OneNoteHTML.resources(in: root) where saved[ref.url] == nil {
            if cancel.isCancelled { break }
            let data: Data
            if ref.url.hasPrefix("data:") {
                guard let decoded = Self.decodeDataURL(ref.url) else { continue }
                data = decoded
            } else if GraphClient.isGraphURL(ref.url) {
                do {
                    data = try await graph.resource(ref.url)
                } catch {
                    log("   ⚠️ \(title) : \(ref.name ?? "image") non téléchargé(e) (\(error.localizedDescription))")
                    continue
                }
            } else {
                continue // lien externe, gardé tel quel
            }
            do {
                index += 1
                let name = try writeAttachment(data, ref: ref, fallbackBase: "\(base)-\(index)", in: attachments)
                saved[ref.url] = toNotebook + "_attachments/" + FileNames.urlEncode(name)
                summary.attachments += 1
            } catch {
                log("   ⚠️ \(title) : \(ref.name ?? "image") non enregistré(e) (\(error.localizedDescription))")
            }
        }

        var converter = OneNoteMarkdown()
        converter.resolve = { saved[$0.url] }
        let tags = OneNoteHTML.tags(in: root)
        var markdown = converter.convert(root)
        if skipIfEmpty && markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if options.frontMatter {
            markdown = Self.frontMatter(title: title.isEmpty ? base : title, page: page, path: path, tags: tags) + markdown
        }
        try markdown.write(to: file, atomically: true, encoding: .utf8)
        if options.setFileDates {
            var attrs: [FileAttributeKey: Any] = [:]
            if let c = page.created { attrs[.creationDate] = c }
            if let m = page.modified ?? page.created { attrs[.modificationDate] = m }
            try? fm.setAttributes(attrs, ofItemAtPath: file.path)
        }
        return true
    }

    // MARK: Pièces jointes

    private func writeAttachment(_ data: Data, ref: ResourceRef, fallbackBase: String, in dir: URL) throws -> String {
        var base = fallbackBase
        var ext = UTType(mimeType: ref.mime)?.preferredFilenameExtension
            ?? String(ref.mime.split(separator: "/").last ?? "bin")
        if let original = ref.name, !original.isEmpty {
            let o = original as NSString
            base = FileNames.sanitize(o.deletingPathExtension)
            if !o.pathExtension.isEmpty { ext = o.pathExtension }
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var used = usedAttachmentNames[dir.path] ?? []
        let name = FileNames.unique(base, used: &used, suffix: "." + ext) + "." + ext
        usedAttachmentNames[dir.path] = used
        try data.write(to: dir.appendingPathComponent(name))
        return name
    }

    private static func decodeDataURL(_ url: String) -> Data? {
        guard let comma = url.firstIndex(of: ","), url[..<comma].contains("base64") else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]), options: .ignoreUnknownCharacters)
    }

    private static func directory(_ base: URL, _ path: [String]) -> URL {
        path.reduce(base) { $0.appendingPathComponent(FileNames.sanitize($1), isDirectory: true) }
    }

    // MARK: En-tête YAML

    static func frontMatter(title: String, page: OneNotePage, path: [String], tags: [String]) -> String {
        // Heure locale sans fuseau (2026-11-08T16:08:47) : forme reconnue comme date-heure par Obsidian.
        let iso = DateFormatter()
        iso.locale = Locale(identifier: "en_US_POSIX")
        iso.timeZone = .current
        iso.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        func quote(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var lines = ["---", "title: \(quote(title))"]
        if let c = page.created { lines.append("created: \(iso.string(from: c))") }
        if let m = page.modified { lines.append("modified: \(iso.string(from: m))") }
        lines.append("notebook: \(quote(path.first ?? ""))")
        lines.append("folder: \(quote(path.joined(separator: "/")))")
        lines.append("source: OneNote")
        if !tags.isEmpty { lines.append("tags:"); lines += tags.map { "  - \(quote($0))" } }
        lines.append("---")
        return lines.joined(separator: "\n") + "\n\n"
    }
}

// MARK: - Coffre Obsidian

/// Obsidian fixe un type par nom de propriété, pour tout le coffre, dans `.obsidian/types.json`.
/// Sans déclaration, une propriété venue d'un fichier importé reste du texte : on déclare
/// `created` et `modified` comme « datetime », sans toucher aux autres propriétés.
enum ObsidianVault {
    enum Result {
        case updated(URL)
        case alreadySet
        case noVault
        case failed(String)
    }

    static let dateProperties = ["created", "modified"]

    /// Cherche le coffre (le dossier qui contient `.obsidian`) depuis la destination en remontant.
    static func root(containing url: URL) -> URL? {
        var dir = url.standardizedFileURL
        while true {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".obsidian").path, isDirectory: &isDir),
               isDir.boolValue {
                return dir
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
    }

    static func declareDateProperties(near destination: URL) -> Result {
        guard let vault = root(containing: destination) else { return .noVault }
        let file = vault.appendingPathComponent(".obsidian/types.json")
        do {
            var json: [String: Any] = [:]
            if let data = try? Data(contentsOf: file), !data.isEmpty {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return .failed("\(file.lastPathComponent) a un format inattendu, non modifié")
                }
                json = object
            }
            var types = json["types"] as? [String: Any] ?? [:]
            guard dateProperties.contains(where: { types[$0] as? String != "datetime" }) else { return .alreadySet }
            dateProperties.forEach { types[$0] = "datetime" }
            json["types"] = types
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: file, options: .atomic)
            return .updated(file)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

// MARK: - Noms de fichiers

enum FileNames {
    /// Nom de fichier sûr, aussi proche que possible du titre de la page.
    static func sanitize(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix(".") { s = "_" + s.dropFirst() }
        // 255 octets maximum pour un nom de fichier (marge pour l'extension et un suffixe).
        while s.utf8.count > 200 { s.removeLast() }
        return s.isEmpty ? "Sans titre" : s
    }

    /// Ajoute « (2) », « (3) »… si le nom est déjà pris (insensible à la casse, comme APFS).
    static func unique(_ name: String, used: inout Set<String>, suffix: String = "") -> String {
        var candidate = name
        var n = 2
        while used.contains((candidate + suffix).lowercased()) {
            candidate = "\(name) (\(n))"
            n += 1
        }
        used.insert((candidate + suffix).lowercased())
        return candidate
    }

    static func urlEncode(_ name: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
    }
}
