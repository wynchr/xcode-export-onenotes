import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security

/// Réglages de l'application enregistrée dans Microsoft Entra (Azure AD).
struct AuthConfig: Equatable {
    var clientID: String
    /// ID ou domaine du locataire (« contoso.onmicrosoft.com »), ou « organizations ».
    var tenant: String

    static let scopes = "offline_access openid profile User.Read Notes.Read.All"

    /// Plateforme « iOS / macOS » dans Entra : l'URI de redirection dérive de l'identifiant de l'app.
    static var redirectScheme: String { "msauth." + (Bundle.main.bundleIdentifier ?? "local.exportnotes.ExportOneNote") }
    static var redirectURI: String { redirectScheme + "://auth" }

    var isComplete: Bool { !clientID.trimmed.isEmpty && !tenant.trimmed.isEmpty }

    fileprivate var endpoint: String {
        "https://login.microsoftonline.com/\(tenant.trimmed)/oauth2/v2.0"
    }
    fileprivate var keychainAccount: String { "\(tenant.trimmed.lowercased())|\(clientID.trimmed.lowercased())" }
}

enum AuthError: LocalizedError {
    case notConfigured
    case notSignedIn
    case cancelled
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Renseignez l'ID d'application (client) et le locataire."
        case .notSignedIn: return "Pas de session Microsoft : connectez-vous dans l'app."
        case .cancelled: return "Connexion annulée."
        case .server(let message): return message
        }
    }
}

/// Connexion OAuth 2 (code d'autorisation + PKCE) au compte Microsoft pro ou école.
/// Le jeton de renouvellement est gardé dans le trousseau macOS.
actor MicrosoftAuth {
    let config: AuthConfig
    private var accessToken: String?
    private var expiry = Date.distantPast

    init(config: AuthConfig) { self.config = config }

    var hasStoredSession: Bool { Keychain.read(account: config.keychainAccount) != nil }

    /// Jeton d'accès valide, renouvelé si besoin.
    func token() async throws -> String {
        if let accessToken, expiry.timeIntervalSinceNow > 120 { return accessToken }
        guard let refresh = Keychain.read(account: config.keychainAccount) else { throw AuthError.notSignedIn }
        try await requestToken([
            "grant_type": "refresh_token",
            "refresh_token": refresh,
        ])
        return accessToken!
    }

    /// Ouvre la page de connexion Microsoft (navigateur système) et récupère les jetons.
    func signIn() async throws {
        guard config.isComplete else { throw AuthError.notConfigured }
        let verifier = Self.randomURLSafe(32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)

        var components = URLComponents(string: config.endpoint + "/authorize")!
        components.queryItems = [
            .init(name: "client_id", value: config.clientID.trimmed),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: AuthConfig.redirectURI),
            .init(name: "response_mode", value: "query"),
            .init(name: "scope", value: AuthConfig.scopes),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "select_account"),
        ]
        let callback = try await BrowserSignIn.run(url: components.url!, scheme: AuthConfig.redirectScheme)
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        if let error = value("error") {
            throw AuthError.server(Self.explain(error, value("error_description")))
        }
        guard value("state") == state, let code = value("code") else {
            throw AuthError.server("Réponse de connexion inattendue.")
        }
        try await requestToken([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": AuthConfig.redirectURI,
            "code_verifier": verifier,
        ])
    }

    func signOut() {
        Keychain.delete(account: config.keychainAccount)
        accessToken = nil
        expiry = .distantPast
    }

    private func requestToken(_ params: [String: String]) async throws {
        var request = URLRequest(url: URL(string: config.endpoint + "/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var all = params
        all["client_id"] = config.clientID.trimmed
        all["scope"] = AuthConfig.scopes
        request.httpBody = all.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)

        let (data, _) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let error = json["error"] as? String {
            // Jeton de renouvellement expiré ou révoqué : il faudra se reconnecter.
            if error == "invalid_grant" { Keychain.delete(account: config.keychainAccount) }
            throw AuthError.server(Self.explain(error, json["error_description"] as? String))
        }
        guard let access = json["access_token"] as? String else {
            throw AuthError.server("Réponse du serveur Microsoft illisible.")
        }
        accessToken = access
        expiry = Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600)
        if let refresh = json["refresh_token"] as? String {
            Keychain.save(refresh, account: config.keychainAccount)
        }
    }

    /// Message lisible pour les erreurs les plus probables sur un compte d'entreprise.
    private static func explain(_ code: String, _ description: String?) -> String {
        let detail = description?.components(separatedBy: "\r\n").first ?? code
        if detail.contains("AADSTS65001") || detail.contains("AADSTS90094") || detail.contains("AADSTS90008") {
            return "Votre organisation demande l'accord d'un administrateur pour cette app (lecture OneNote). \(detail)"
        }
        if detail.contains("AADSTS700016") {
            return "ID d'application introuvable dans ce locataire : vérifiez l'ID et le locataire. \(detail)"
        }
        if detail.contains("AADSTS50011") {
            return "URI de redirection refusée : ajoutez la plateforme « iOS / macOS » avec l'identifiant \(Bundle.main.bundleIdentifier ?? ""). \(detail)"
        }
        if detail.contains("AADSTS50194") {
            return "App enregistrée pour votre seule organisation : mettez l'ID de l'annuaire (locataire) au lieu de « organizations ». \(detail)"
        }
        if detail.contains("AADSTS7000218") {
            return "Autorisez les flux de clients publics dans l'enregistrement de l'app (Authentification). \(detail)"
        }
        if code == "access_denied" { return "Connexion refusée. \(detail)" }
        return detail
    }

    private static func randomURLSafe(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes).base64URL
    }
}

// MARK: - Fenêtre de connexion

/// Page de connexion dans une session web du système (cookies partagés avec Safari).
@MainActor
private final class BrowserSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static var current: BrowserSignIn?
    private var session: ASWebAuthenticationSession?

    static func run(url: URL, scheme: String) async throws -> URL {
        let runner = BrowserSignIn()
        current = runner
        defer { current = nil }
        return try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: AuthError.cancelled)
                } else {
                    continuation.resume(throwing: error ?? AuthError.cancelled)
                }
            }
            session.presentationContextProvider = runner
            session.prefersEphemeralWebBrowserSession = false
            runner.session = session
            if !session.start() {
                continuation.resume(throwing: AuthError.server("Impossible d'ouvrir la page de connexion."))
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first ?? NSWindow() }
    }
}

// MARK: - Trousseau

private enum Keychain {
    static let service = "ExportOneNote.refresh-token"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func read(account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ value: String, account: String) {
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(account)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    static func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}

// MARK: - Utilitaires

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    fileprivate var formEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
