import Foundation

// MARK: - Providers & accounts

enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case oneDrive, googleDrive, dropbox, local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .oneDrive: "OneDrive"
        case .googleDrive: "Google Drive"
        case .dropbox: "Dropbox"
        case .local: "Folder on this Mac"
        }
    }

    var symbol: String {
        switch self {
        case .oneDrive: "cloud.fill"
        case .googleDrive: "internaldrive.fill"
        case .dropbox: "shippingbox.fill"
        case .local: "folder.fill"
        }
    }

    /// Local folders need no credentials; cloud providers need a client ID in `AppConfig`.
    var isConfigured: Bool {
        self == .local || (oauth?.isConfigured ?? false)
    }
}

struct IgnoredFolder: Codable, Hashable, Identifiable, Sendable {
    var accountID: String
    var path: String

    var id: String { accountID + "|" + path }

    var displayName: String {
        path.isEmpty ? "Top level" : (path as NSString).lastPathComponent
    }

    func matches(_ item: MediaItem) -> Bool {
        guard item.accountID == accountID else { return false }
        if path.isEmpty { return item.folder.isEmpty }
        return item.folder == path || item.folder.hasPrefix(path + "/")
    }
}

struct Account: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var kind: ProviderKind
    var displayName: String
    var detail: String?
    var rootPath: String?          // local folders only
    var addedAt: Date
}

/// A cloud folder that an official sync app (OneDrive, Google Drive, Dropbox, iCloud) keeps on this Mac.
struct DetectedFolder: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let symbol: String
    var id: String { url.standardizedFileURL.path }
}

// MARK: - Media

enum MediaKind: String, Codable, Sendable {
    case photo, video
}

struct MediaItem: Codable, Identifiable, Hashable, Sendable {
    var id: String                 // "<accountID>#<remoteID>"
    var accountID: String
    var remoteID: String
    var name: String
    var kind: MediaKind
    var date: Date
    var size: Int64
    var width: Int?
    var height: Int?
    var folder: String             // "" = root
    var mimeType: String?
    var versionTag: String?        // etag / rev / checksum, used to invalidate caches
    var latitude: Double?          // from EXIF / QuickTime / Spotlight GPS
    var longitude: Double?
    var duration: Double? = nil    // video duration in seconds
    var cameraMake: String? = nil
    var cameraModel: String? = nil
    var lensModel: String? = nil
    var focalLength: Double? = nil // mm
    var aperture: Double? = nil    // f-number
    var exposureTime: Double? = nil // seconds
    var iso: Int? = nil
    var locationName: String? = nil
    var metadataVersion: Int? = nil

    init(
        id: String,
        accountID: String,
        remoteID: String,
        name: String,
        kind: MediaKind,
        date: Date,
        size: Int64,
        width: Int? = nil,
        height: Int? = nil,
        folder: String,
        mimeType: String? = nil,
        versionTag: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        duration: Double? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        focalLength: Double? = nil,
        aperture: Double? = nil,
        exposureTime: Double? = nil,
        iso: Int? = nil,
        locationName: String? = nil,
        metadataVersion: Int? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.remoteID = remoteID
        self.name = name
        self.kind = kind
        self.date = date
        self.size = size
        self.width = width
        self.height = height
        self.folder = folder
        self.mimeType = mimeType
        self.versionTag = versionTag
        self.latitude = latitude
        self.longitude = longitude
        self.duration = duration
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.focalLength = focalLength
        self.aperture = aperture
        self.exposureTime = exposureTime
        self.iso = iso
        self.locationName = locationName
        self.metadataVersion = metadataVersion
    }

    static func makeID(accountID: String, remoteID: String) -> String {
        accountID + "#" + remoteID
    }
}

enum MediaTypes {
    static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp",
        "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2"
    ]
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Zero-bridging extension slice (returns `""` for dotfiles or names without an extension).
    static func extensionSlice(_ name: String) -> Substring {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return "" }
        let after = name.index(after: dot)
        return after < name.endIndex ? name[after...] : ""
    }

    static func stemSlice(_ name: String) -> Substring {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return name[...] }
        return name[..<dot]
    }

    static func kind(name: String, mime: String?) -> MediaKind? {
        if let mime {
            if mime.hasPrefix("image/") { return .photo }
            if mime.hasPrefix("video/") { return .video }
        }
        let rawExt = extensionSlice(name)
        guard !rawExt.isEmpty else { return nil }
        let ext = rawExt.lowercased()
        if photoExtensions.contains(ext) { return .photo }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }
}

// MARK: - Live Photos

/// iOS uploads a Live Photo to cloud storage as two files: `IMG_1234.HEIC` and a short
/// `IMG_1234.MOV` next to it. This pairs them so the app shows one item and streams the clip.
enum LivePhotoPairing {
    /// Motion clips are ~3 s; anything much bigger is a regular video that happens to share a name.
    static let maxClipBytes: Int64 = 40_000_000
    private static let stillExtensions: Set<String> = ["heic", "heif", "jpg", "jpeg"]

    private static func key(_ item: MediaItem) -> String {
        let base = MediaTypes.stemSlice(item.name).lowercased()
        return item.accountID + "|" + item.folder.lowercased() + "|" + base
    }

    /// - Returns: `map` from still-photo ID to its clip, and `hidden`, the IDs of clips that
    ///   should not appear as separate videos.
    static func pair(_ items: [MediaItem]) -> (map: [String: MediaItem], hidden: Set<String>) {
        var clips: [String: MediaItem] = [:]
        for v in items where v.kind == .video
            && v.size <= maxClipBytes
            && MediaTypes.extensionSlice(v.name).caseInsensitiveCompare("mov") == .orderedSame {
            clips[key(v)] = v
        }
        if clips.isEmpty { return ([:], []) }

        var map: [String: MediaItem] = [:]
        var hidden = Set<String>()
        for p in items where p.kind == .photo {
            let ext = MediaTypes.extensionSlice(p.name)
            guard !ext.isEmpty, stillExtensions.contains(ext.lowercased()) else { continue }
            if let clip = clips[key(p)] {
                map[p.id] = clip
                hidden.insert(clip.id)
            }
        }
        return (map, hidden)
    }
}

// MARK: - Sync plumbing

struct SyncBatch: Sendable {
    var upserts: [MediaItem] = []
    var deletedRemoteIDs: [String] = []
    /// Remote IDs that are paths: removes the path itself and everything beneath it.
    var deletedPathPrefixes: [String] = []
}

struct SyncOutcome: Sendable {
    var cursor: String?
    /// When non-nil the provider did a full listing: anything not in this set was deleted.
    var authoritativeRemoteIDs: Set<String>?
}

typealias SyncEmit = @Sendable (SyncBatch) async -> Void

/// How to reach the original bytes of an item (a pre-signed URL, an authenticated URL, or a file).
struct MediaAccess: Sendable {
    var url: URL
    var headers: [String: String] = [:]
}

// MARK: - Provider protocol

protocol CloudProvider: Sendable {
    var kind: ProviderKind { get }
    /// Interactive sign-in (or folder picker). Returns the new account.
    func connect() async throws -> Account
    /// Lists media, streaming batches through `emit`. Pass the previous cursor for an incremental sync.
    func sync(account: Account, cursor: String?, emit: SyncEmit) async throws -> SyncOutcome
    func thumbnail(for item: MediaItem, account: Account, maxPixel: Int) async throws -> Data
    func access(for item: MediaItem, account: Account) async throws -> MediaAccess
    func disconnect(account: Account) async
    /// Moves the item to the Trash / recycle bin (recoverable). Read-only sources throw.
    func delete(_ item: MediaItem, account: Account) async throws
}

extension CloudProvider {
    func delete(_ item: MediaItem, account: Account) async throws {
        throw GalleryError.unsupported("\(kind.title) is connected read-only, so items can't be deleted from here.")
    }

    func disconnect(account: Account) async {
        TokenManager.shared.forget(accountID: account.id)
    }
}

enum Providers {
    static func make(_ kind: ProviderKind) -> any CloudProvider {
        switch kind {
        case .oneDrive: return OneDriveProvider()
        case .googleDrive: return GoogleDriveProvider()
        case .dropbox: return DropboxProvider()
        case .local: return LocalFolderProvider()
        }
    }
}
