import Foundation

/// Dropbox API v2. Uses a recursive `list_folder` with a cursor for incremental syncs.
/// Items are keyed by their lower-cased path, which is also what deletions report.
struct DropboxProvider: CloudProvider {
    var kind: ProviderKind { .dropbox }

    private let rpc = "https://api.dropboxapi.com/2"
    private let content = "https://content.dropboxapi.com/2"

    // MARK: Connect

    func connect() async throws -> Account {
        guard let config = kind.oauth, config.isConfigured else { throw GalleryError.notConfigured(kind) }
        let token = try await OAuthFlow.authorize(config)

        struct Me: Decodable {
            struct Name: Decodable { let display_name: String? }
            let account_id: String
            let name: Name?
            let email: String?
        }
        let data = try await bearerRequest(URL(string: "\(rpc)/users/get_current_account")!,
                                           token: token.accessToken, method: "POST")
        let me = try JSONDecoder().decode(Me.self, from: data)

        let id = "\(kind.rawValue):\(me.account_id)"
        try await TokenManager.shared.store(token, accountID: id)
        return Account(id: id, kind: kind,
                       displayName: me.name?.display_name ?? me.email ?? "Dropbox",
                       detail: me.email, rootPath: nil, addedAt: .now)
    }

    // MARK: Sync

    func sync(account: Account, cursor: String?, emit: SyncEmit) async throws -> SyncOutcome {
        let http = CloudHTTP(kind: kind, accountID: account.id)

        func call(_ endpoint: String, _ body: [String: Any]) async throws -> ListResult {
            let data = try JSONSerialization.data(withJSONObject: body)
            let (resp, _) = try await http.data(
                URL(string: "\(rpc)/files/\(endpoint)")!, method: "POST",
                headers: ["Content-Type": "application/json"], body: data)
            return try JSONDecoder().decode(ListResult.self, from: resp)
        }
        func startList() async throws -> ListResult {
            try await call("list_folder", [
                "path": "", "recursive": true, "include_deleted": false,
                "include_media_info": true, "limit": 2000
            ])
        }

        var isFull = (cursor == nil)
        var page: ListResult
        if let cursor {
            do {
                page = try await call("list_folder/continue", ["cursor": cursor])
            } catch GalleryError.http(let code, let body) where code == 409 && body.contains("reset") {
                isFull = true                       // cursor expired: start over
                page = try await startList()
            }
        } else {
            page = try await startList()
        }

        var seen = Set<String>()
        while true {
            try Task.checkCancellation()
            var batch = SyncBatch()
            for e in page.entries {
                switch e.tag {
                case "deleted":
                    if let p = e.path_lower { batch.deletedPathPrefixes.append(p) }
                case "file":
                    guard let path = e.path_lower, let name = e.name,
                          let mediaKind = MediaTypes.kind(name: name, mime: nil) else { continue }
                    let meta = e.media_info?.metadata
                    let date = meta?.time_taken.flatMap(DateParsing.iso)
                        ?? e.client_modified.flatMap(DateParsing.iso)
                        ?? e.server_modified.flatMap(DateParsing.iso)
                        ?? .now
                    let display = e.path_display ?? path
                    let dir = (display as NSString).deletingLastPathComponent
                    let folder = String(dir.drop(while: { $0 == "/" }))

                    let lat = PlaceKey.isValid(meta?.location?.latitude, meta?.location?.longitude) ? meta?.location?.latitude : nil
                    let lon = lat != nil ? meta?.location?.longitude : nil
                    let duration: Double? = (meta?.duration).flatMap { $0 > 0 ? Double($0) / 1000.0 : nil }

                    if isFull { seen.insert(path) }
                    batch.upserts.append(MediaItem(
                        id: MediaItem.makeID(accountID: account.id, remoteID: path),
                        accountID: account.id, remoteID: path, name: name, kind: mediaKind,
                        date: date, size: e.size ?? 0,
                        width: meta?.dimensions?.width, height: meta?.dimensions?.height,
                        folder: folder, mimeType: nil, versionTag: e.rev,
                        latitude: lat, longitude: lon, duration: duration, metadataVersion: 2))
                default:
                    break
                }
            }
            await emit(batch)
            if !page.has_more { break }
            page = try await call("list_folder/continue", ["cursor": page.cursor])
        }
        return SyncOutcome(cursor: page.cursor, authoritativeRemoteIDs: isFull ? seen : nil)
    }

    // MARK: Thumbnails & originals

    func thumbnail(for item: MediaItem, account: Account, maxPixel: Int) async throws -> Data {
        let size: String
        switch maxPixel {
        case ..<129: size = "w128h128"
        case ..<257: size = "w256h256"
        case ..<481: size = "w480h320"
        case ..<641: size = "w640h480"
        case ..<1025: size = "w1024h768"
        default: size = "w2048h1536"
        }
        let arg = try argHeader([
            "resource": [".tag": "path", "path": item.remoteID],
            "format": "jpeg", "size": size, "mode": "bestfit"
        ])
        let (data, _) = try await CloudHTTP(kind: kind, accountID: account.id).data(
            URL(string: "\(content)/files/get_thumbnail_v2")!, method: "POST",
            headers: ["Dropbox-API-Arg": arg])
        return data
    }

    func access(for item: MediaItem, account: Account) async throws -> MediaAccess {
        struct Link: Decodable { let link: String }
        let body = try JSONSerialization.data(withJSONObject: ["path": item.remoteID])
        let (data, _) = try await CloudHTTP(kind: kind, accountID: account.id).data(
            URL(string: "\(rpc)/files/get_temporary_link")!, method: "POST",
            headers: ["Content-Type": "application/json"], body: body)
        let link = try JSONDecoder().decode(Link.self, from: data)
        guard let url = URL(string: link.link) else { throw GalleryError.badResponse }
        return MediaAccess(url: url)
    }

    /// Dropbox requires the JSON in `Dropbox-API-Arg` to be pure ASCII, with other characters \u-escaped.
    private func argHeader(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        let json = String(decoding: data, as: UTF8.self)
        var out = ""
        for u in json.unicodeScalars {
            if u.value < 128 {
                out.unicodeScalars.append(u)
            } else if u.value <= 0xFFFF {
                out += String(format: "\\u%04x", u.value)
            } else {
                let v = u.value - 0x10000
                out += String(format: "\\u%04x\\u%04x", 0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF))
            }
        }
        return out
    }
}

// MARK: - Dropbox payloads

private struct ListResult: Decodable {
    let entries: [Entry]
    let cursor: String
    let has_more: Bool

    struct Entry: Decodable {
        let tag: String
        let name: String?
        let path_lower: String?
        let path_display: String?
        let size: Int64?
        let client_modified: String?
        let server_modified: String?
        let rev: String?
        let media_info: MediaInfo?

        enum CodingKeys: String, CodingKey {
            case tag = ".tag"
            case name, path_lower, path_display, size, client_modified, server_modified, rev, media_info
        }

        struct MediaInfo: Decodable {
            let metadata: Meta?
            struct Meta: Decodable {
                let dimensions: Dimensions?
                let time_taken: String?
                let location: Location?
                let duration: Int64?
                struct Dimensions: Decodable { let width: Int?; let height: Int? }
                struct Location: Decodable { let latitude: Double?; let longitude: Double? }
            }
        }
    }
}
