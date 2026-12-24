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
        graph.isCancelled = { cancel.isCancelled }
        graph.onWait = { date in
            log("⏳ Limite de Microsoft atteinte (120 requêtes par minute, 400 par heure) : reprise automatique vers "
                + date.formatted(date: .omitted, time: .shortened))
        }
    }

    private let fm = FileManager.default
    private var summary = ExportSummary()
    /// Noms déjà pris dans chaque dossier `_attachments` (un par bloc-notes).
    private var usedAttachmentNames: [String: Set<String>] = [:]
    private var usedNamesByDir: [String: Set<String>] = [:]
    /// Fichier exporté de chaque page (par GUID OneNote), pour les liens entre pages.
    private var fileByPageGUID: [String: URL] = [:]
    private var writtenFiles: [URL] = []
    /// `_attachments` est dans le dossier du bloc-notes : Destination/Bloc-notes/_attachments.
    private func attachmentsDir(notebook: String) -> URL {
        options.destination
            .appendingPathComponent(FileNames.sanitize(notebook), isDirectory: true)
            .appendingPathComponent("_attachments", isDirectory: true)
    }

    func run(_ jobs: [ExportJob]) async -> ExportSummary {
        summary = ExportSummary()

        // 1. Liste des pages de chaque section, pour connaître le total.
        var listed: [Int: Result<[OneNotePage], Error>] = [:]
        let graph = self.graph
        await withTaskGroup(of: (Int, Result<[OneNotePage], Error>).self) { group in
            var next = 0
            func addNext() {
                guard next < jobs.count, !cancel.isCancelled else { return }
                let i = next, id = jobs[i].sectionID
                next += 1
                group.addTask { (i, await Result { try await graph.pages(section: id) }) }
            }
            for _ in 0..<4 { addNext() }
            for await (i, result) in group { listed[i] = result; addNext() }
        }
        var work: [(ExportJob, [OneNotePage])] = []
        for (i, job) in jobs.enumerated() {
            switch listed[i] {
            case .success(let pages): work.append((job, pages))
            case .failure(let error):
                if cancel.isCancelled { break }
                log("⚠️ \(job.path.joined(separator: " / ")) : \(error.localizedDescription)")
                summary.failed += 1
            case nil: break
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
            // Pages lues trois à la fois en avance (contenu et pièces jointes),
            // puis écrites dans l'ordre. Pas d'avance si les fichiers existants sont gardés.
            var pending: [Int: Task<Fetched, Error>] = [:]
            func prefetch(from start: Int) {
                guard options.overwrite else { return }
                for i in start..<min(start + 3, pages.count) where pending[i] == nil {
                    let page = pages[i], title = (page.title ?? "").trimmed
                    pending[i] = Task { try await self.fetch(page, title: title) }
                }
            }
            defer { pending.values.forEach { $0.cancel() } }

            var parents: [(level: Int, name: String)] = []
            for (index, page) in pages.enumerated() {
                if cancel.isCancelled { break }
                defer { processed += 1; progress(processed, total) }
                prefetch(from: index)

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
                    summary.folders += 1
                }

                let file = fileDir.appendingPathComponent(base + ".md")
                let shown = (fileSubpath + [base]).joined(separator: "/") + ".md"
                if !options.overwrite && fm.fileExists(atPath: file.path) {
                    if let guid = page.pageGUID { fileByPageGUID[guid] = file }
                    summary.skipped += 1
                    continue
                }
                do {
                    try fm.createDirectory(at: fileDir, withIntermediateDirectories: true)
                    let fetched: Fetched
                    if let task = pending.removeValue(forKey: index) {
                        fetched = try await task.value
                    } else {
                        fetched = try await fetch(page, title: title)
                    }
                    // Annulé pendant la lecture : ne pas écrire une page à qui il manque des images.
                    if cancel.isCancelled { break }
                    let written = try write(fetched, page: page, title: title, base: base, to: file,
                                                   depth: job.path.count + fileSubpath.count, path: job.path,
                                                   skipIfEmpty: hasSubpages)
                    if written {
                        if hasSubpages {
                            // Une sous-page du même nom prendra « (2) ».
                            var inner = usedNamesByDir[fileDir.path] ?? []
                            _ = FileNames.unique(base, used: &inner)
                            usedNamesByDir[fileDir.path] = inner
                        }
                        if let guid = page.pageGUID { fileByPageGUID[guid] = file }
                        writtenFiles.append(file)
                        summary.written += 1
                        log("   ✓ " + shown)
                    } else {
                        log("   📂 " + fileSubpath.joined(separator: "/") + "/ (page sans contenu propre)")
                    }
                } catch {
                    if cancel.isCancelled { break }
                    summary.failed += 1
                    log("   ⚠️ \(title.isEmpty ? "Sans titre" : title) : \(error.localizedDescription)")
                }
            }
        }

        if cancel.isCancelled { log("⏹ Export annulé.") }
        relinkPages()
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

    /// Contenu d'une page et ses images et fichiers joints, téléchargés.
    struct Fetched {
        let html: String
        let refs: [ResourceRef]
        let data: [Int: Data]
    }

    private func fetch(_ page: OneNotePage, title: String) async throws -> Fetched {
        let html = try await graph.content(page: page.id)
        var seen = Set<String>()
        let refs = OneNoteHTML.resources(in: HTMLParser.parse(html)).filter { seen.insert($0.url).inserted }
        return Fetched(html: html, refs: refs, data: await download(refs, title: title))
    }

    private func write(_ fetched: Fetched, page: OneNotePage, title: String, base: String, to file: URL,
                       depth: Int, path: [String], skipIfEmpty: Bool = false) throws -> Bool {
        let root = HTMLParser.parse(fetched.html)

        // Images et fichiers joints, enregistrés avant la conversion.
        var saved: [String: String] = [:]
        var index = 0
        // Lien relatif depuis le dossier de la page jusqu'au dossier du bloc-notes (path[0]).
        let toNotebook = String(repeating: "../", count: max(0, depth - 1))
        let attachments = attachmentsDir(notebook: path.first ?? "")
        for (i, ref) in fetched.refs.enumerated() {
            guard let data = fetched.data[i] else { continue }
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

    // MARK: Liens entre pages

    /// Remplace les liens « onenote:…page-id={…} » par un lien relatif vers le fichier
    /// exporté de la page visée, quand elle fait partie de l'export. Les autres restent tels quels.
    private func relinkPages() {
        guard !fileByPageGUID.isEmpty,
              let regex = try? NSRegularExpression(pattern: #"\]\((onenote:[^)\s]*)\)"#) else { return }
        var converted = 0
        var external = 0
        for file in writtenFiles {
            guard let text = try? String(contentsOf: file, encoding: .utf8), text.contains("onenote:") else { continue }
            let ns = text as NSString
            var result = ""
            var last = 0
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let urlRange = match.range(at: 1)
                let url = ns.substring(with: urlRange)
                result += ns.substring(with: NSRange(location: last, length: urlRange.location - last))
                if let guid = OneNoteLink.pageGUID(in: url), let target = fileByPageGUID[guid] {
                    result += Self.relativeLink(from: file.deletingLastPathComponent(), to: target)
                    converted += 1
                } else {
                    result += url
                    external += 1
                }
                last = urlRange.location + urlRange.length
            }
            result += ns.substring(from: last)
            if result != text { try? result.write(to: file, atomically: true, encoding: .utf8) }
        }
        if converted > 0 { log("🔗 \(converted) lien(s) entre pages converti(s) en liens vers les fichiers exportés") }
        if external > 0 { log("ℹ️ \(external) lien(s) vers des pages hors de cet export laissé(s) vers OneNote") }
    }

    /// « ../../Autre section/Page.md », encodé pour Markdown.
    static func relativeLink(from dir: URL, to file: URL) -> String {
        // Forme composée (« é » et non « e » + accent) : c'est celle qu'Obsidian compare.
        let a = dir.standardizedFileURL.pathComponents.map(\.precomposedStringWithCanonicalMapping)
        let b = file.standardizedFileURL.pathComponents.map(\.precomposedStringWithCanonicalMapping)
        var common = 0
        while common < a.count && common < b.count - 1 && a[common] == b[common] { common += 1 }
        let up = Array(repeating: "..", count: a.count - common)
        return (up + b[common...].map(FileNames.urlEncode)).joined(separator: "/")
    }

    // MARK: Pièces jointes

    /// Télécharge les ressources de la page, trois à la fois (Graph limite le débit par utilisateur).
    /// Renvoie les données par position ; les liens externes et les échecs sont absents.
    private func download(_ refs: [ResourceRef], title: String) async -> [Int: Data] {
        var result: [Int: Data] = [:]
        let graph = self.graph
        let cancel = self.cancel
        await withTaskGroup(of: (Int, Data?, String?).self) { group in
            var next = 0
            func addNext() {
                guard next < refs.count else { return }
                let i = next, ref = refs[i]
                next += 1
                group.addTask {
                    if cancel.isCancelled { return (i, nil, nil) }
                    if ref.url.hasPrefix("data:") { return (i, Self.decodeDataURL(ref.url), nil) }
                    guard GraphClient.isGraphURL(ref.url) else { return (i, nil, nil) } // lien externe, gardé tel quel
                    do { return (i, try await graph.resource(ref.url), nil) }
                    catch { return (i, nil, error.localizedDescription) }
                }
            }
            for _ in 0..<3 { addNext() }
            for await (i, data, error) in group {
                if let data { result[i] = data }
                if let error, !cancel.isCancelled { log("   ⚠️ \(title) : \(refs[i].name ?? "image") non téléchargé(e) (\(error))") }
                addNext()
            }
        }
        return result
    }

    private func writeAttachment(_ data: Data, ref: ResourceRef, fallbackBase: String, in dir: URL) throws -> String {
        var base = fallbackBase
        // OneNote annonce parfois un type faux (un PDF imprimé dans la page arrive
        // en « application/x-msmetafile ») : le contenu du fichier fait foi.
        var ext = Self.sniffExtension(data)
            ?? UTType(mimeType: ref.mime)?.preferredFilenameExtension
            ?? String(ref.mime.split(separator: "/").last ?? "bin")
        // « Facture.pdf-1.pdf » → « Facture-1.pdf ».
        let suffix = "." + ext.lowercased()
        if ref.name == nil, let dash = base.range(of: "-", options: .backwards),
           base[..<dash.lowerBound].lowercased().hasSuffix(suffix) {
            base = String(base[..<dash.lowerBound].dropLast(suffix.count)) + String(base[dash.lowerBound...])
        }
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

    private static func sniffExtension(_ data: Data) -> String? {
        let b = [UInt8](data.prefix(48))
        func starts(_ sig: [UInt8]) -> Bool { b.count >= sig.count && Array(b[0..<sig.count]) == sig }
        if starts([0x25, 0x50, 0x44, 0x46]) { return "pdf" }                // %PDF
        if starts([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if starts([0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if b.count >= 12, starts([0x52, 0x49, 0x46, 0x46]), Array(b[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        if b.count >= 44, Array(b[40..<44]) == [0x20, 0x45, 0x4D, 0x46] { return "emf" } // « EMF »
        return nil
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
