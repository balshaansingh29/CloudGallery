import Foundation

/// Client IDs for the cloud services. Register your own app with each provider (see README),
/// then either paste the IDs below, or provide them as environment variables / UserDefaults keys
/// with the names shown.
enum AppConfig {
    static let bundleID = "com.cloudgallery.app"

    /// Direct web sign-in (OAuth) needs a client ID registered by the app's developer, so the
    /// Connect buttons and Client ID fields are hidden unless this is switched on.
    /// The default way to add a source is the one-click "Add" for folders your sync apps already keep.
    static let enableAPISignIn = false

    static var oneDriveClientID: String {
        value("ONEDRIVE_CLIENT_ID", fallback: "YOUR_ONEDRIVE_CLIENT_ID")
    }
    static var googleClientID: String {
        value("GOOGLE_CLIENT_ID", fallback: "YOUR_GOOGLE_CLIENT_ID.apps.googleusercontent.com")
    }
    static var dropboxAppKey: String {
        value("DROPBOX_APP_KEY", fallback: "YOUR_DROPBOX_APP_KEY")
    }

    private static func value(_ key: String, fallback: String) -> String {
        if let v = ProcessInfo.processInfo.environment[key], !v.isEmpty { return v }
        if let v = UserDefaults.standard.string(forKey: key), !v.isEmpty { return v }
        return fallback
    }
}

struct OAuthConfig: Sendable {
    let clientID: String
    let authURL: URL
    let tokenURL: URL
    let redirectURI: String
    let callbackScheme: String
    let scopes: [String]
    let extraAuthParams: [String: String]

    var isConfigured: Bool { !clientID.isEmpty && !clientID.contains("YOUR_") }
}

extension ProviderKind {
    var oauth: OAuthConfig? {
        switch self {
        case .oneDrive:
            let scheme = "msauth.\(AppConfig.bundleID)"
            return OAuthConfig(
                clientID: AppConfig.oneDriveClientID,
                authURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!,
                tokenURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!,
                redirectURI: "\(scheme)://auth",
                callbackScheme: scheme,
                scopes: ["Files.Read", "offline_access", "User.Read"],
                extraAuthParams: ["prompt": "select_account"]
            )
        case .googleDrive:
            let prefix = AppConfig.googleClientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
            let scheme = "com.googleusercontent.apps.\(prefix)"
            return OAuthConfig(
                clientID: AppConfig.googleClientID,
                authURL: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
                tokenURL: URL(string: "https://oauth2.googleapis.com/token")!,
                redirectURI: "\(scheme):/oauth2redirect",
                callbackScheme: scheme,
                scopes: ["https://www.googleapis.com/auth/drive.readonly"],
                extraAuthParams: ["access_type": "offline", "prompt": "consent"]
            )
        case .dropbox:
            return OAuthConfig(
                clientID: AppConfig.dropboxAppKey,
                authURL: URL(string: "https://www.dropbox.com/oauth2/authorize")!,
                tokenURL: URL(string: "https://api.dropboxapi.com/oauth2/token")!,
                redirectURI: "cloudgallery://dropbox-auth",
                callbackScheme: "cloudgallery",
                scopes: ["files.metadata.read", "files.content.read", "account_info.read"],
                extraAuthParams: ["token_access_type": "offline"]
            )
        case .local:
            return nil
        }
    }
}

enum AppPaths {
    static var support: URL { directory(.applicationSupportDirectory) }
    static var caches: URL { directory(.cachesDirectory) }

    private static func directory(_ d: FileManager.SearchPathDirectory) -> URL {
        let url = FileManager.default.urls(for: d, in: .userDomainMask)[0]
            .appendingPathComponent("CloudGallery", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
