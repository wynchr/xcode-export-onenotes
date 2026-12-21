import SwiftUI

struct ContentView: View {
    @ObservedObject var state: AppState

    var body: some View {
        HSplitView {
            leftPane
                .frame(minWidth: 340, idealWidth: 400)
            exportPane
                .frame(minWidth: 400, idealWidth: 460)
        }
        .frame(minHeight: 560)
        .task { state.resume() }
    }

    // MARK: Compte et carnets

    private var leftPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            accountBox
            if state.isSignedIn { notebooksPane } else { Spacer() }
        }
        .padding()
    }

    private var accountBox: some View {
        GroupBox("Compte Microsoft (pro ou école)") {
            VStack(alignment: .leading, spacing: 8) {
                if let account = state.account {
                    HStack {
                        Image(systemName: "person.crop.circle.badge.checkmark").foregroundStyle(.green)
                        Text(account).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Se déconnecter") { state.signOut() }
                            .disabled(state.isExporting)
                    }
                } else {
                    LabeledContent("ID d'application") {
                        TextField("00000000-0000-0000-0000-000000000000", text: $state.clientID)
                            .textFieldStyle(.roundedBorder)
                    }
                    LabeledContent("Locataire") {
                        TextField("organizations, ID ou domaine", text: $state.tenant)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("URI de redirection : \(AuthConfig.redirectURI)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Spacer()
                        if state.isSigningIn { ProgressView().controlSize(.small) }
                        Button("Se connecter…") { state.signIn() }
                            .disabled(state.isSigningIn || !state.config.isComplete)
                    }
                }
                if let error = state.authError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(4)
        }
    }

    private var notebooksPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Bloc-notes", selection: Binding(get: { state.notebookID }, set: { state.chooseNotebook($0) })) {
                    if state.notebookID == nil { Text("Choisir…").tag(String?.none) }
                    ForEach(state.notebooks, id: \.id) { book in
                        Text(book.name).tag(Optional(book.id))
                    }
                }
                .disabled(state.isExporting || state.notebooks.isEmpty)
                Button {
                    state.load()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Relire les blocs-notes et sections")
                .disabled(state.isLoading || state.isExporting)
            }

            HStack {
                Text("Sections à exporter").font(.headline)
                Spacer()
                Menu("Sélection") {
                    Button("PARA (Projets, Domaines, Ressources, Archives)") { state.selectPARA() }
                    Button("Tout cocher") { state.selectAll(true) }
                    Button("Tout décocher") { state.selectAll(false) }
                    Divider()
                    Button("Tout déplier") { state.allNodes.forEach { $0.isExpanded = true } }
                    Button("Tout replier") { state.allNodes.forEach { $0.isExpanded = false } }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(state.isExporting || state.roots.isEmpty)
            }

            Group {
                if state.isLoading {
                    ProgressView(state.loadingMessage)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = state.loadError {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                        Text(error).multilineTextAlignment(.center).textSelection(.enabled)
                        Button("Réessayer") { state.load() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else if state.notebookID == nil {
                    Text(state.notebooks.isEmpty ? "Aucun bloc-notes trouvé." : "Choisissez un bloc-notes.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(state.roots) { node in
                            TreeRow(node: node, onChange: state.selectionChanged)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    .disabled(state.isExporting)
                }
            }

            Text("\(state.selectedSections.count) section(s) sélectionnée(s)")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Export

    private var exportPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Destination") {
                HStack {
                    Image(systemName: "folder")
                    Text(state.destination?.path ?? "Aucun dossier choisi")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(state.destination == nil ? .secondary : .primary)
                        .help(state.destination?.path ?? "")
                    Spacer()
                    Button("Choisir…") { state.chooseDestination() }
                        .disabled(state.isExporting)
                }
                .padding(4)
            }

            GroupBox("Options") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Remplacer les fichiers déjà exportés", isOn: $state.overwrite)
                    Toggle("En-tête YAML (titre, dates, carnet, tags)", isOn: $state.frontMatter)
                    Toggle("Dates des fichiers = dates des pages", isOn: $state.setFileDates)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
                .disabled(state.isExporting)
            }

            HStack {
                if state.isExporting {
                    Button("Annuler", role: .cancel) { state.cancelExport() }
                } else {
                    Button {
                        state.startExport()
                    } label: {
                        Label("Exporter en Markdown", systemImage: "square.and.arrow.up")
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.destination == nil || state.selectedSections.isEmpty || state.isLoading || !state.isSignedIn)
                }
                Spacer()
                Button("Ouvrir dans le Finder") { state.revealDestination() }
                    .disabled(state.destination == nil)
            }

            if state.isExporting && state.total == 0 {
                ProgressView { Text("Liste des pages…").font(.callout) }
            } else if state.isExporting || state.total > 0 {
                ProgressView(value: Double(state.processed), total: Double(max(state.total, 1))) {
                    Text(state.isExporting
                         ? "Export : \(state.processed) / \(state.total) pages"
                         : (state.lastSummary ?? ""))
                        .font(.callout)
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(state.log) { line in
                            Text(line.text)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                .onChange(of: state.log.count) {
                    if let last = state.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .padding()
    }
}

/// Un niveau de l'arbre et, s'il en a, ses sous-niveaux (dépliables).
private struct TreeRow: View {
    @ObservedObject var node: FolderNode
    let onChange: () -> Void

    var body: some View {
        if let children = node.children {
            DisclosureGroup(isExpanded: $node.isExpanded) {
                ForEach(children) { TreeRow(node: $0, onChange: onChange) }
            } label: {
                FolderRow(node: node, onChange: onChange)
            }
        } else {
            FolderRow(node: node, onChange: onChange)
        }
    }
}

private struct FolderRow: View {
    @ObservedObject var node: FolderNode
    let onChange: () -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { node.isOn }, set: { node.setOn($0); onChange() })) {
            Label {
                Text(node.name)
                    .fontWeight(node.isSection ? .regular : .semibold)
            } icon: {
                Image(systemName: node.icon)
                    .foregroundStyle(node.isSection ? Color.secondary : Color.accentColor)
            }
        }
        .toggleStyle(.checkbox)
    }
}
