import Foundation

/// Utilisation sans interface (après une première connexion dans l'app) :
///
///     ExportOneNote.app/Contents/MacOS/ExportOneNote --list
///     ExportOneNote.app/Contents/MacOS/ExportOneNote --notebook "Mon bloc-notes" --list
///     ExportOneNote.app/Contents/MacOS/ExportOneNote --notebook "Mon bloc-notes" --export "Groupe/Section" --to ~/Export
///     ExportOneNote.app/Contents/MacOS/ExportOneNote --notebook "Mon bloc-notes" --all --to ~/Export
///     ExportOneNote.app/Contents/MacOS/ExportOneNote --convert-html page.html
///
/// Un seul bloc-notes à la fois. `--export` prend le nom d'un groupe de sections ou d'une
/// section, ou un chemin « Groupe/Section » ; tout ce qu'il contient suit.
enum CommandLineMode {
    static func runIfRequested() -> Int32? {
        let args = CommandLine.arguments
        let known = ["--list", "--notebook", "--export", "--all", "--para", "--to", "--convert-html", "--help"]
        guard args.contains(where: known.contains) else { return nil }

        func values(after flag: String) -> [String] {
            args.indices.filter { args[$0] == flag && $0 + 1 < args.count }.map { args[$0 + 1] }
        }

        if args.contains("--help") {
            print("""
            --list                     affiche les blocs-notes (avec --notebook : ses sections)
            --notebook NOM             bloc-notes à utiliser (un seul)
            --export NOM [--export …]  groupe ou section (nom ou chemin A/B) à exporter
            --all                      exporte tout le bloc-notes
            --para                     exporte ce qui s'appelle PROJETS, DOMAINES, RESSOURCES, ARCHIVES
            --to DOSSIER               destination
            --no-front-matter, --keep-existing
            --convert-html FICHIER     convertit un fichier HTML OneNote et affiche le Markdown
            """)
            return 0
        }

        if let file = values(after: "--convert-html").first {
            guard let html = try? String(contentsOfFile: file, encoding: .utf8) else {
                fputs("Fichier illisible : \(file)\n", stderr)
                return 1
            }
            let root = HTMLParser.parse(html)
            let tags = OneNoteHTML.tags(in: root)
            if !tags.isEmpty { print("<!-- tags : \(tags.joined(separator: ", ")) -->") }
            print(OneNoteMarkdown().convert(root), terminator: "")
            return 0
        }

        return blocking { await runOnline(args, values: values) }
    }

    private static func runOnline(_ args: [String], values: (String) -> [String]) async -> Int32 {
        let defaults = UserDefaults.standard
        let config = AuthConfig(clientID: defaults.string(forKey: AppState.Keys.clientID) ?? "",
                                tenant: defaults.string(forKey: AppState.Keys.tenant) ?? "organizations")
        let graph = GraphClient(auth: MicrosoftAuth(config: config))

        let books: [OneNoteContainer]
        do {
            books = try await graph.notebookList()
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }
        guard let bookName = values("--notebook").first else {
            if args.contains("--list") {
                books.forEach { print($0.name) }
                return 0
            }
            fputs("--notebook NOM est obligatoire (voir --list).\n", stderr)
            return 1
        }
        guard let book = books.first(where: { $0.name == bookName }) else {
            fputs("Bloc-notes introuvable : \(bookName)\n", stderr)
            return 1
        }
        let roots: [FolderNode]
        do {
            roots = FolderNode.build(from: try await graph.notebookContents(book.id), parentPath: [book.name])
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }

        if args.contains("--list") {
            func show(_ node: FolderNode, _ depth: Int) {
                print(String(repeating: "  ", count: depth) + node.name + (node.isSection ? "" : "/"))
                node.children?.forEach { show($0, depth + 1) }
            }
            roots.forEach { show($0, 0) }
            return 0
        }

        guard let to = values("--to").first else {
            fputs("--to DOSSIER est obligatoire.\n", stderr)
            return 1
        }
        let all = roots.flatMap(\.flattened)
        var selected: [FolderNode] = []
        for wanted in values("--export") {
            let match = all.filter { $0.path.dropFirst().joined(separator: "/") == wanted || $0.name == wanted }
            if match.isEmpty { fputs("Introuvable : \(wanted)\n", stderr) }
            selected += match
        }
        if args.contains("--para") { selected += all.filter(\.isParaRoot) }
        if args.contains("--all") { selected += roots }
        let sections = selected.flatMap(\.flattened).filter(\.isSection)
        var seen = Set<String>()
        let jobs = sections.filter { seen.insert($0.id).inserted }.map { ExportJob(sectionID: $0.id, path: $0.path) }
        guard !jobs.isEmpty else {
            fputs("Aucune section à exporter.\n", stderr)
            return 1
        }

        let destination = URL(fileURLWithPath: (to as NSString).expandingTildeInPath, isDirectory: true)
        let options = ExportOptions(destination: destination,
                                    overwrite: !args.contains("--keep-existing"),
                                    frontMatter: !args.contains("--no-front-matter"),
                                    setFileDates: true)
        let summary = await Exporter(graph: graph, options: options, log: { print($0) }).run(jobs)
        print("— " + summary.description)
        return summary.failed == 0 ? 0 : 2
    }

    /// Exécute du code asynchrone depuis l'initialisation de l'app, avant l'interface.
    private static func blocking(_ body: @escaping () async -> Int32) -> Int32 {
        final class Box: @unchecked Sendable { var value: Int32 = 1 }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await body()
            done.signal()
        }
        done.wait()
        return box.value
    }
}
