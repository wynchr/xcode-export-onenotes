import Foundation

// MARK: - Modèles

/// Carnet, groupe de sections ou section, dans l'arbre de sélection.
struct OneNoteContainer {
    enum Kind { case notebook, sectionGroup, section }
    let id: String
    let name: String
    let kind: Kind
    var children: [OneNoteContainer] = []
}

struct OneNotePage: Decodable {
    let id: String
    let title: String?
    let createdDateTime: String?
    let lastModifiedDateTime: String?
    /// 0 pour une page, 1 ou 2 pour une sous-page (avec `pagelevel=true`).
    let level: Int?
    let order: Int?
    let links: PageLinks?

    struct PageLinks: Decodable {
        let oneNoteClientUrl: Href?
        struct Href: Decodable { let href: String? }
    }

    /// GUID de la page dans OneNote (« page-id={…} » du lien client), utilisé par les liens entre pages.
    var pageGUID: String? { OneNoteLink.pageGUID(in: links?.oneNoteClientUrl?.href ?? "") }

    var created: Date? { GraphDate.parse(createdDateTime) }
    var modified: Date? { GraphDate.parse(lastModifiedDateTime) }
}

enum OneNoteLink {
    /// « …&page-id={EDF6B6C8-…}&… » ou « …&page-id=edf6b6c8-…&… » → « EDF6B6C8-… », ou `nil`.
    static func pageGUID(in url: String) -> String? {
        let decoded = url.removingPercentEncoding ?? url
        // Les liens écrits dans les pages ont « page-id={GUID} », ceux de Graph « page-id=guid ».
        guard let r = decoded.range(of: "page-id=", options: .caseInsensitive) else { return nil }
        let guid = decoded[r.upperBound...]
            .drop { $0 == "{" }
            .prefix { $0.isHexDigit || $0 == "-" }
            .uppercased()
        return guid.count >= 32 ? guid : nil
    }
}

enum GraphDate {
    static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

private struct Named: Decodable {
    let id: String
    let displayName: String?
}

private struct Page<T: Decodable>: Decodable {
    let value: [T]
    let nextLink: String?
    enum CodingKeys: String, CodingKey {
        case value
        case nextLink = "@odata.nextLink"
    }
}

enum GraphError: LocalizedError {
    case http(Int, String)
    case invalidURL(String)

    var errorDescription: String? {
        switch self {
        case .http(let status, let message): return "Microsoft Graph (\(status)) : \(message)"
        case .invalidURL(let url): return "Adresse invalide : \(url)"
        }
    }
}

// MARK: - Client

/// Lecture seule des carnets OneNote via Microsoft Graph.
final class GraphClient: @unchecked Sendable {
    static let base = "https://graph.microsoft.com/v1.0"
    let auth: MicrosoftAuth
    private let session: URLSession
    private let gate: RequestGate

    /// Consultée pendant les attentes, qui peuvent être longues : permet d'annuler l'export.
    var isCancelled: () -> Bool = { false }
    /// Appelée quand il faut attendre à cause de la limite de Microsoft, avec l'heure de reprise.
    var onWait: (Date) -> Void = { _ in }
    private let lock = NSLock()
    private var announced = Date.distantPast

    init(auth: MicrosoftAuth, configuration: URLSessionConfiguration = .default, gate: RequestGate = .shared) {
        self.auth = auth
        self.gate = gate
        configuration.timeoutIntervalForRequest = 120
        session = URLSession(configuration: configuration)
    }

    /// Nom affiché du compte connecté.
    func me() async throws -> String {
        let data = try await get(Self.base + "/me?$select=displayName,userPrincipalName")
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let name = json["displayName"] as? String ?? ""
        let upn = json["userPrincipalName"] as? String ?? ""
        return name.isEmpty ? upn : (upn.isEmpty ? name : "\(name) (\(upn))")
    }

    /// Liste des blocs-notes, sans leur contenu (un seul appel).
    func notebookList() async throws -> [OneNoteContainer] {
        let books: [Named] = try await list(Self.base + "/me/onenote/notebooks?$select=id,displayName&$orderby=displayName")
        return books.filter(Self.isShown).map { OneNoteContainer(id: $0.id, name: $0.displayName ?? "Sans nom", kind: .notebook) }
    }

    /// Les sauvegardes de OneNote (« Section.onebak ») ne sont pas proposées.
    private static func isShown(_ item: Named) -> Bool {
        !(item.displayName ?? "").trimmingCharacters(in: .whitespaces).lowercased().hasSuffix(".onebak")
    }

    /// Groupes de sections et sections d'un bloc-notes, sur autant de niveaux qu'il y en a.
    func notebookContents(_ id: String) async throws -> [OneNoteContainer] {
        try await contents(of: "/me/onenote/notebooks/\(id)")
    }

    private func contents(of path: String) async throws -> [OneNoteContainer] {
        // Groupes et sections demandés en même temps, puis les groupes en parallèle.
        async let groupList: [Named] = list(Self.base + path + "/sectionGroups?$select=id,displayName")
        async let sectionList: [Named] = list(Self.base + path + "/sections?$select=id,displayName")
        let groups = try await groupList.filter(Self.isShown)
        let sections = try await sectionList.filter(Self.isShown)
        let nested = try await withThrowingTaskGroup(of: (Int, [OneNoteContainer]).self) { tasks in
            for (i, g) in groups.enumerated() {
                tasks.addTask { (i, try await self.contents(of: "/me/onenote/sectionGroups/\(g.id)")) }
            }
            var byIndex: [Int: [OneNoteContainer]] = [:]
            for try await (i, kids) in tasks { byIndex[i] = kids }
            return byIndex
        }
        var children = groups.enumerated().map { i, g in
            OneNoteContainer(id: g.id, name: g.displayName ?? "Sans nom", kind: .sectionGroup, children: nested[i] ?? [])
        }
        children += sections.map { OneNoteContainer(id: $0.id, name: $0.displayName ?? "Sans nom", kind: .section) }
        return children
    }

    /// Pages d'une section, dans l'ordre de OneNote (sous-pages juste après leur page).
    func pages(section id: String) async throws -> [OneNotePage] {
        let pages: [OneNotePage] = try await list(
            Self.base + "/me/onenote/sections/\(id)/pages?pagelevel=true&$top=100")
        return pages.enumerated()
            .sorted { ($0.element.order ?? $0.offset, $0.offset) < ($1.element.order ?? $1.offset, $1.offset) }
            .map(\.element)
    }

    /// HTML de la page.
    func content(page id: String) async throws -> String {
        String(decoding: try await get(Self.base + "/me/onenote/pages/\(id)/content"), as: UTF8.self)
    }

    /// Image ou fichier joint. Le jeton n'est envoyé qu'à Microsoft Graph.
    func resource(_ url: String) async throws -> Data {
        try await get(url)
    }

    static func isGraphURL(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return host == "graph.microsoft.com"
    }

    // MARK: HTTP

    private func list<T: Decodable>(_ first: String) async throws -> [T] {
        var items: [T] = []
        var next: String? = first
        while let url = next {
            let page = try JSONDecoder().decode(Page<T>.self, from: try await get(url))
            items += page.value
            next = page.nextLink
        }
        return items
    }

    /// GET authentifié, au rythme permis par Microsoft. Un refus pour débit (429) n'est jamais
    /// un échec : on attend, puis on redemande. Les autres erreurs passagères ont cinq essais.
    private func get(_ address: String) async throws -> Data {
        guard Self.isGraphURL(address),
              let url = URL(string: address)
                ?? address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
        else { throw GraphError.invalidURL(address) }

        var failures = 0
        while true {
            var request = URLRequest(url: url)
            try await waitForTurn()
            let data: Data
            let response: URLResponse
            do {
                request.setValue("Bearer " + (try await auth.token()), forHTTPHeaderField: "Authorization")
                (data, response) = try await session.data(for: request)
                await gate.leave()
            } catch {
                await gate.leave()
                failures += 1
                guard error is URLError, failures < 5 else { throw error }
                try await pause(until: Date().addingTimeInterval(Double(failures) * 2))
                continue
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if (200..<300).contains(status) {
                await gate.accepted()
                return data
            }
            let retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            if status == 429 {
                await gate.refused(retryAfter: retryAfter)
                continue
            }
            failures += 1
            if [502, 503, 504].contains(status) && failures < 5 {
                try await pause(until: Date().addingTimeInterval(retryAfter ?? Double(5 * failures)))
                continue
            }
            throw GraphError.http(status, Self.message(from: data))
        }
    }

    private func waitForTurn() async throws {
        while true {
            if isCancelled() { throw CancellationError() }
            switch await gate.enter() {
            case .go: return
            case .wait(let date):
                if date.timeIntervalSinceNow > 10 { announce(date) }
                // Par tranches d'une seconde au plus, pour réagir vite à une annulation.
                try await Task.sleep(nanoseconds: UInt64(max(0.05, min(1, date.timeIntervalSinceNow)) * 1_000_000_000))
            }
        }
    }

    private func pause(until date: Date) async throws {
        while date.timeIntervalSinceNow > 0 {
            if isCancelled() { throw CancellationError() }
            try await Task.sleep(nanoseconds: UInt64(max(0.05, min(1, date.timeIntervalSinceNow)) * 1_000_000_000))
        }
    }

    /// Une seule annonce par pause, même si plusieurs requêtes attendent.
    private func announce(_ date: Date) {
        let isNew = lock.withLock { () -> Bool in
            guard date.timeIntervalSince(announced) > 10 else { return false }
            announced = date
            return true
        }
        if isNew { onWait(date) }
    }

    private static func message(from data: Data) -> String {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = json?["error"] as? [String: Any]
        let code = error?["code"] as? String
        let message = error?["message"] as? String ?? String(decoding: data.prefix(300), as: UTF8.self)
        // Codes OneNote courants : https://learn.microsoft.com/graph/onenote-error-codes
        switch code {
        case "10006": return "section protégée par mot de passe"
        case "10008": return "bibliothèque SharePoint trop volumineuse pour l'API OneNote (plus de 5 000 éléments OneNote)"
        default: return code.map { "\($0) – \(message)" } ?? message
        }
    }
}
