import AppKit
import Foundation

/// Carnet, groupe de sections ou section dans l'arbre de sélection.
final class FolderNode: ObservableObject, Identifiable {
    let id: String
    let name: String
    let kind: OneNoteContainer.Kind
    /// Chemin relatif dans la destination (noms tels qu'affichés dans OneNote).
    let path: [String]
    var children: [FolderNode]?
    @Published var isOn = false
    /// Tous les niveaux sont dépliés à l'ouverture.
    @Published var isExpanded = true

    init(id: String, name: String, kind: OneNoteContainer.Kind, path: [String], children: [FolderNode]?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.path = path
        self.children = children
    }

    /// Cocher un carnet ou un groupe coche aussi tout ce qu'il contient.
    func setOn(_ value: Bool) {
        isOn = value
        children?.forEach { $0.setOn(value) }
    }

    var flattened: [FolderNode] { [self] + (children ?? []).flatMap(\.flattened) }
    var isSection: Bool { kind == .section }

    var icon: String {
        switch kind {
        case .notebook: return "book.closed"
        case .sectionGroup: return "folder.fill"
        case .section: return "folder"
        }
    }

    static func build(from containers: [OneNoteContainer], parentPath: [String] = []) -> [FolderNode] {
        containers.map { c in
            let path = parentPath + [c.name]
            let kids = build(from: c.children, parentPath: path)
            return FolderNode(id: c.id, name: c.name, kind: c.kind, path: path, children: kids.isEmpty ? nil : kids)
        }
    }

    /// Méthode PARA (PROJETS, DOMAINES, RESSOURCES, ARCHIVES), en ignorant un préfixe (emoji, numéro).
    var isParaRoot: Bool {
        let letters = name.drop { !$0.isLetter }.uppercased()
            .folding(options: .diacriticInsensitive, locale: nil)
        return ["PROJET", "DOMAINE", "RESSOURCE", "ARCHIVE"].contains { letters.hasPrefix($0) }
    }
}

struct LogLine: Identifiable {
    let id = UUID()
    let text: String
}

@MainActor
final class AppState: ObservableObject {
    // Compte
    @Published var clientID: String { didSet { defaults.set(clientID, forKey: Keys.clientID) } }
    @Published var tenant: String { didSet { defaults.set(tenant, forKey: Keys.tenant) } }
    @Published var account: String?
    @Published var isSigningIn = false
    @Published var authError: String?

    // Bloc-notes choisi, puis ses groupes de sections et sections
    @Published var notebooks: [OneNoteContainer] = []
    @Published var notebookID: String? { didSet { defaults.set(notebookID, forKey: Keys.notebook) } }
    @Published var roots: [FolderNode] = []
    @Published var isLoading = false
    @Published var loadingMessage = ""
    @Published var loadError: String?

    // Export
    @Published var destination: URL? {
        didSet { defaults.set(destination?.path, forKey: Keys.destination) }
    }
    @Published var overwrite: Bool { didSet { defaults.set(overwrite, forKey: Keys.overwrite) } }
    @Published var frontMatter: Bool { didSet { defaults.set(frontMatter, forKey: Keys.frontMatter) } }
    @Published var setFileDates: Bool { didSet { defaults.set(setFileDates, forKey: Keys.fileDates) } }

    @Published var isExporting = false
    @Published var processed = 0
    @Published var total = 0
    @Published var log: [LogLine] = []
    @Published var lastSummary: String?

    private var auth: MicrosoftAuth?
    private var token: CancelToken?
    private let defaults = UserDefaults.standard

    enum Keys {
        static let clientID = "clientID"
        static let tenant = "tenant"
        static let destination = "destination"
        static let selection = "selectedIDs"
        static let notebook = "notebookID"
        static let overwrite = "overwrite"
        static let frontMatter = "frontMatter"
        static let fileDates = "setFileDates"
    }

    init() {
        defaults.register(defaults: [Keys.overwrite: true, Keys.frontMatter: true, Keys.fileDates: true,
                                     Keys.tenant: "organizations"])
        clientID = defaults.string(forKey: Keys.clientID) ?? ""
        tenant = defaults.string(forKey: Keys.tenant) ?? "organizations"
        overwrite = defaults.bool(forKey: Keys.overwrite)
        frontMatter = defaults.bool(forKey: Keys.frontMatter)
        setFileDates = defaults.bool(forKey: Keys.fileDates)
        notebookID = defaults.string(forKey: Keys.notebook)
        if let path = defaults.string(forKey: Keys.destination) {
            destination = URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    var config: AuthConfig { AuthConfig(clientID: clientID, tenant: tenant) }
    var isSignedIn: Bool { account != nil }

    private func currentAuth() -> MicrosoftAuth {
        if let auth, auth.config == config { return auth }
        let fresh = MicrosoftAuth(config: config)
        auth = fresh
        return fresh
    }

    // MARK: Connexion

    /// Au lancement : reprend la session gardée dans le trousseau, s'il y en a une.
    func resume() {
        guard config.isComplete, account == nil else { return }
        let auth = currentAuth()
        Task {
            guard await auth.hasStoredSession else { return }
            await finishSignIn(auth)
        }
    }

    func signIn() {
        guard config.isComplete else { authError = AuthError.notConfigured.localizedDescription; return }
        let auth = currentAuth()
        isSigningIn = true
        authError = nil
        Task {
            do {
                try await auth.signIn()
                await finishSignIn(auth)
            } catch AuthError.cancelled {
                isSigningIn = false
            } catch {
                isSigningIn = false
                authError = error.localizedDescription
            }
        }
    }

    private func finishSignIn(_ auth: MicrosoftAuth) async {
        do {
            account = try await GraphClient(auth: auth).me()
            authError = nil
            load()
        } catch {
            authError = error.localizedDescription
        }
        isSigningIn = false
    }

    func signOut() {
        let auth = currentAuth()
        Task { await auth.signOut() }
        account = nil
        notebooks = []
        roots = []
    }

    // MARK: Carnets

    var allNodes: [FolderNode] { roots.flatMap(\.flattened) }
    var selectedSections: [FolderNode] { allNodes.filter { $0.isOn && $0.isSection } }

    var notebookName: String? { notebooks.first { $0.id == notebookID }?.name }

    /// Liste des blocs-notes (rapide) ; le contenu n'est lu que pour celui qu'on choisit.
    func load() {
        isLoading = true
        loadingMessage = "Lecture des blocs-notes…"
        loadError = nil
        let graph = GraphClient(auth: currentAuth())
        Task {
            do {
                notebooks = try await graph.notebookList()
                isLoading = false
                if let id = notebookID, notebooks.contains(where: { $0.id == id }) {
                    loadSections()
                } else {
                    notebookID = nil
                    roots = []
                }
            } catch {
                loadError = error.localizedDescription
                isLoading = false
            }
        }
    }

    func chooseNotebook(_ id: String?) {
        guard id != notebookID || roots.isEmpty else { return }
        notebookID = id
        roots = []
        if id != nil { loadSections() }
    }

    /// Groupes de sections et sections du bloc-notes choisi.
    func loadSections() {
        guard let id = notebookID, let name = notebookName else { return }
        isLoading = true
        loadingMessage = "Lecture des sections de « \(name) »…"
        loadError = nil
        let graph = GraphClient(auth: currentAuth())
        Task {
            do {
                let contents = try await graph.notebookContents(id)
                guard notebookID == id else { return } // un autre bloc-notes a été choisi entre-temps
                roots = FolderNode.build(from: contents, parentPath: [name])
                let saved = Set(defaults.stringArray(forKey: Keys.selection) ?? [])
                if allNodes.contains(where: { saved.contains($0.id) }) {
                    allNodes.forEach { $0.isOn = saved.contains($0.id) }
                } else {
                    allNodes.filter(\.isParaRoot).forEach { $0.setOn(true) }
                }
            } catch {
                guard notebookID == id else { return }
                loadError = error.localizedDescription
            }
            isLoading = false
        }
    }

    func selectionChanged() {
        objectWillChange.send()
        defaults.set(allNodes.filter(\.isOn).map(\.id), forKey: Keys.selection)
    }

    func selectAll(_ value: Bool) {
        roots.forEach { $0.setOn(value) }
        selectionChanged()
    }

    func selectPARA() {
        roots.forEach { $0.setOn(false) }
        allNodes.filter(\.isParaRoot).forEach { $0.setOn(true) }
        selectionChanged()
    }

    // MARK: Destination

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choisir"
        panel.message = "Dossier où écrire les fichiers Markdown"
        if let destination { panel.directoryURL = destination }
        if panel.runModal() == .OK, let url = panel.url {
            destination = url
        }
    }

    func revealDestination() {
        guard let destination else { return }
        NSWorkspace.shared.activateFileViewerSelecting([destination])
    }

    // MARK: Export

    func startExport() {
        guard let destination, !isExporting else { return }
        let jobs = selectedSections.map { ExportJob(sectionID: $0.id, path: $0.path) }
        guard !jobs.isEmpty else { return }

        let options = ExportOptions(destination: destination, overwrite: overwrite,
                                    frontMatter: frontMatter, setFileDates: setFileDates)
        let token = CancelToken()
        self.token = token
        total = 0
        processed = 0
        log = []
        lastSummary = nil
        isExporting = true
        let graph = GraphClient(auth: currentAuth())

        Task.detached {
            let exporter = Exporter(
                graph: graph, options: options, cancel: token,
                log: { line in DispatchQueue.main.async { self.log.append(LogLine(text: line)) } },
                progress: { n, total in DispatchQueue.main.async { self.processed = n; self.total = total } })
            let summary = await exporter.run(jobs)
            await MainActor.run {
                self.isExporting = false
                self.lastSummary = summary.description
                self.log.append(LogLine(text: "— " + summary.description))
            }
        }
    }

    func cancelExport() {
        token?.cancel()
    }
}
