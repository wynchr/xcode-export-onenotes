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

    init(auth: MicrosoftAuth) {
        self.auth = auth
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        session = URLSession(configuration: config)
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

    /// GET authentifié, avec nouvelles tentatives sur limitation de débit (429) et erreurs passagères.
    private func get(_ address: String) async throws -> Data {
        guard Self.isGraphURL(address),
              let url = URL(string: address)
                ?? address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
        else { throw GraphError.invalidURL(address) }

        var attempt = 0
        while true {
            attempt += 1
            var request = URLRequest(url: url)
            request.setValue("Bearer " + (try await auth.token()), forHTTPHeaderField: "Authorization")
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                if attempt < 4 { try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000); continue }
                throw error
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) { return data }

            let retryable = status == 429 || status == 502 || status == 503 || status == 504
            if retryable && attempt < 6 {
                let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                let wait = header.flatMap(Double.init) ?? Double(min(60, 5 * attempt))
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }
            throw GraphError.http(status, Self.message(from: data))
        }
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
