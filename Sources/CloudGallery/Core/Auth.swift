import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security

// MARK: - Keychain

enum Keychain {
    private static let service = "com.cloudgallery.app.tokens"

    static func save(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else { throw GalleryError.keychain(status) }
    }

    static func load(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - OAuth 2.0 + PKCE

struct OAuthToken: Codable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
}

@MainActor
private final class WebAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
        }
    }
}

enum OAuthFlow {
    @MainActor private static var active: (ASWebAuthenticationSession, WebAuthPresenter)?

    /// Runs the full authorization-code + PKCE flow in the system web authentication sheet.
    @MainActor
    static func authorize(_ config: OAuthConfig) async throws -> OAuthToken {
        let verifier = randomURLSafe(byteCount: 48)
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = randomURLSafe(byteCount: 16)

        var comps = URLComponents(url: config.authURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        for (k, v) in config.extraAuthParams { items.append(URLQueryItem(name: k, value: v)) }
        comps.queryItems = items

        let callback = try await webAuth(url: comps.url!, scheme: config.callbackScheme)
        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let err = query.first(where: { $0.name == "error" })?.value {
            let desc = query.first(where: { $0.name == "error_description" })?.value ?? err
            throw GalleryError.authFailed(desc)
        }
        guard query.first(where: { $0.name == "state" })?.value == state,
              let code = query.first(where: { $0.name == "code" })?.value else {
            throw GalleryError.authFailed("The sign-in response was invalid.")
        }
        return try await tokenRequest(config, params: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": config.redirectURI,
            "code_verifier": verifier,
            "client_id": config.clientID
        ])
    }

    static func refresh(_ config: OAuthConfig, refreshToken: String) async throws -> OAuthToken {
        try await tokenRequest(config, params: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": config.clientID
        ], previousRefresh: refreshToken)
    }

    // MARK: Internals

    @MainActor
    private static func webAuth(url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let presenter = WebAuthPresenter()
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callbackURL, error in
                if let error {
                    let ns = error as NSError
                    if ns.domain == ASWebAuthenticationSessionErrorDomain,
                       ns.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        cont.resume(throwing: GalleryError.cancelled)
                    } else {
                        cont.resume(throwing: error)
                    }
                } else if let callbackURL {
                    cont.resume(returning: callbackURL)
                } else {
                    cont.resume(throwing: GalleryError.badResponse)
                }
            }
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = false
            active = (session, presenter)      // keep both alive for the duration of the flow
            if !session.start() {
                cont.resume(throwing: GalleryError.authFailed("Could not open the sign-in window."))
            }
        }
    }

    private static func tokenRequest(
        _ config: OAuthConfig,
        params: [String: String],
        previousRefresh: String? = nil
    ) async throws -> OAuthToken {
        var req = URLRequest(url: config.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formEncode(params).data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw GalleryError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw GalleryError.authFailed("HTTP \(http.statusCode): \(String(data: data, encoding: .utf8) ?? "")")
        }

        struct Response: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Int?
        }
        let r = try JSONDecoder().decode(Response.self, from: data)
        return OAuthToken(
            accessToken: r.access_token,
            refreshToken: r.refresh_token ?? previousRefresh,
            expiresAt: Date().addingTimeInterval(TimeInterval(r.expires_in ?? 3600))
        )
    }

    private static func formEncode(_ params: [String: String]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return params.map { k, v in
            let key = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let val = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(key)=\(val)"
        }.joined(separator: "&")
    }

    private static func randomURLSafe(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Token manager (Keychain-backed, auto-refreshing)

actor TokenManager {
    static let shared = TokenManager()

    private var inflight: [String: Task<OAuthToken, Error>] = [:]

    func store(_ token: OAuthToken, accountID: String) throws {
        let data = try JSONEncoder().encode(token)
        try Keychain.save(data, account: accountID)
    }

    nonisolated func forget(accountID: String) {
        Keychain.delete(account: accountID)
    }

    private func load(_ accountID: String) -> OAuthToken? {
        guard let data = Keychain.load(account: accountID) else { return nil }
        return try? JSONDecoder().decode(OAuthToken.self, from: data)
    }

    func accessToken(accountID: String, kind: ProviderKind, forceRefresh: Bool = false) async throws -> String {
        guard let config = kind.oauth, let current = load(accountID) else { throw GalleryError.noToken }
        if !forceRefresh && current.expiresAt.timeIntervalSinceNow > 60 { return current.accessToken }
        if let running = inflight[accountID] { return try await running.value.accessToken }
        guard let refreshToken = current.refreshToken else { throw GalleryError.noToken }

        let task = Task { try await OAuthFlow.refresh(config, refreshToken: refreshToken) }
        inflight[accountID] = task
        defer { inflight[accountID] = nil }
        let fresh = try await task.value
        try store(fresh, accountID: accountID)
        return fresh.accessToken
    }
}
