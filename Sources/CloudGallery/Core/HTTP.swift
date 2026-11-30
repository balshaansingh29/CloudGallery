import Foundation

enum GalleryError: LocalizedError {
    case notConfigured(ProviderKind)
    case authFailed(String)
    case http(Int, String)
    case keychain(OSStatus)
    case noToken
    case cancelled
    case badResponse
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured(let k): "\(k.title) isn't set up yet. Add your app's client ID (see the README)."
        case .authFailed(let m): "Sign-in failed: \(m)"
        case .http(let code, let body): "The server returned HTTP \(code). \(body.prefix(200))"
        case .keychain(let s): "Keychain error (\(s))."
        case .noToken: "Your session expired. Please remove and re-add this source."
        case .cancelled: "Cancelled."
        case .badResponse: "Unexpected response from the server."
        case .unsupported(let m): m
        }
    }
}

enum DateParsing {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let exif: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    static func iso(_ s: String) -> Date? {
        fractional.date(from: s) ?? plain.date(from: s)
    }

    static func exifDate(_ s: String) -> Date? {
        exif.date(from: s)
    }
}

/// A plain bearer-token request, used before an account (and its stored token) exists.
func bearerRequest(
    _ url: URL,
    token: String,
    method: String = "GET",
    headers: [String: String] = [:],
    body: Data? = nil
) async throws -> Data {
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.httpBody = body
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse else { throw GalleryError.badResponse }
    guard (200..<300).contains(http.statusCode) else {
        throw GalleryError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
    }
    return data
}

/// Authenticated HTTP for an existing account: attaches the token, refreshes once on 401,
/// and backs off on 429/5xx.
struct CloudHTTP: Sendable {
    let kind: ProviderKind
    let accountID: String

    func authorizationHeader() async throws -> String {
        let token = try await TokenManager.shared.accessToken(accountID: accountID, kind: kind)
        return "Bearer \(token)"
    }

    @discardableResult
    func data(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var refreshed = false
        for attempt in 0..<5 {
            try Task.checkCancellation()
            let token = try await TokenManager.shared.accessToken(
                accountID: accountID, kind: kind, forceRefresh: false)

            var req = URLRequest(url: url)
            req.httpMethod = method
            req.httpBody = body
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw GalleryError.badResponse }

            switch http.statusCode {
            case 200..<300:
                return (data, http)
            case 401 where !refreshed:
                refreshed = true
                _ = try await TokenManager.shared.accessToken(
                    accountID: accountID, kind: kind, forceRefresh: true)
            case 429, 500, 502, 503, 504:
                let retryAfter = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "")
                let wait = retryAfter ?? pow(2, Double(attempt))
                try await Task.sleep(nanoseconds: UInt64(min(wait, 30) * 1_000_000_000))
            default:
                throw GalleryError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
            }
        }
        throw GalleryError.http(0, "Too many retries.")
    }

    func json<T: Decodable>(_ type: T.Type, _ url: URL) async throws -> T {
        let (data, _) = try await self.data(url)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// Resolves a folder ID to a readable path ("Pictures/2024/Italy"), caching every level.
actor FolderPathResolver {
    typealias Fetch = @Sendable (String) async throws -> (name: String, parent: String?)

    private var cache: [String: String] = [:]

    func path(for id: String, fetch: Fetch) async -> String {
        var chain: [(id: String, name: String)] = []
        var current: String? = id
        var base = ""

        while let cur = current, chain.count < 14 {
            if let hit = cache[cur] { base = hit; break }
            guard let info = try? await fetch(cur) else { break }
            chain.append((cur, info.name))
            current = info.parent
        }

        var path = base
        for entry in chain.reversed() {
            if !entry.name.isEmpty { path = path.isEmpty ? entry.name : path + "/" + entry.name }
            cache[entry.id] = path
        }
        return path
    }
}
