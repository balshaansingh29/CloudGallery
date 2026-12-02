import Foundation

/// OneDrive via Microsoft Graph. Uses the drive `delta` endpoint, so after the first full
/// listing every sync only transfers what changed.
struct OneDriveProvider: CloudProvider {
    var kind: ProviderKind { .oneDrive }
    private let graph = "https://graph.microsoft.com/v1.0"

    // MARK: Connect

    func connect() async throws -> Account {
        guard let config = kind.oauth, config.isConfigured else { throw GalleryError.notConfigured(kind) }
        let token = try await OAuthFlow.authorize(config)

        struct Me: Decodable {
            let id: String
            let displayName: String?
            let userPrincipalName: String?
            let mail: String?
        }
        let data = try await bearerRequest(URL(string: "\(graph)/me")!, token: token.accessToken)
        let me = try JSONDecoder().decode(Me.self, from: data)

        let id = "\(kind.rawValue):\(me.id)"
        try await TokenManager.shared.store(token, accountID: id)
        return Account(
            id: id, kind: kind,
            displayName: me.displayName ?? me.userPrincipalName ?? "OneDrive",
            detail: me.mail ?? me.userPrincipalName,
            rootPath: nil, addedAt: .now)
    }

    // MARK: Sync

    func sync(account: Account, cursor: String?, emit: SyncEmit) async throws -> SyncOutcome {
        let http = CloudHTTP(kind: kind, accountID: account.id)
        let resolver = FolderPathResolver()
        let graph = self.graph

        let fetchFolder: FolderPathResolver.Fetch = { id in
            let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            let info = try await http.json(FolderInfo.self, URL(string: "\(graph)/me/drive/items/\(encoded)")!)
            if info.root != nil { return ("", nil) }
            return (info.name ?? "", info.parentReference?.id)
        }

        var next: URL?
        if let cursor, let url = URL(string: cursor) {
            next = url
        } else {
            var c = URLComponents(string: "\(graph)/me/drive/root/delta")!
            c.queryItems = [
                URLQueryItem(name: "$select",
                             value: "id,name,size,file,image,photo,video,location,parentReference,fileSystemInfo,deleted,eTag"),
                URLQueryItem(name: "$top", value: "500")
            ]
            next = c.url
        }

        var deltaLink: String?
        while let url = next {
            try Task.checkCancellation()
            let page = try await http.json(DeltaPage.self, url)

            var batch = SyncBatch()
            for e in page.value {
                if e.deleted != nil { batch.deletedRemoteIDs.append(e.id); continue }
                guard let name = e.name, let file = e.file,
                      let mediaKind = MediaTypes.kind(name: name, mime: file.mimeType) else { continue }

                let date = e.photo?.takenDateTime.flatMap(DateParsing.iso)
                    ?? e.fileSystemInfo?.createdDateTime.flatMap(DateParsing.iso)
                    ?? .now
                let w = mediaKind == .photo ? (e.image?.width ?? e.video?.width) : (e.video?.width ?? e.image?.width)
                let h = mediaKind == .photo ? (e.image?.height ?? e.video?.height) : (e.video?.height ?? e.image?.height)
                let lat = PlaceKey.isValid(e.location?.latitude, e.location?.longitude) ? e.location?.latitude : nil
                let lon = lat != nil ? e.location?.longitude : nil
                let duration: Double? = (e.video?.duration).flatMap { $0 > 0 ? Double($0) / 1000.0 : nil }
                let exposureTime: Double? = {
                    guard let num = e.photo?.exposureNumerator, let den = e.photo?.exposureDenominator, den > 0, num > 0 else {
                        return nil
                    }
                    return num / den
                }()
                var folder = ""
                if let parent = e.parentReference?.id {
                    folder = await resolver.path(for: parent, fetch: fetchFolder)
                }

                batch.upserts.append(MediaItem(
                    id: MediaItem.makeID(accountID: account.id, remoteID: e.id),
                    accountID: account.id, remoteID: e.id, name: name, kind: mediaKind,
                    date: date, size: e.size ?? 0, width: w, height: h,
                    folder: folder, mimeType: file.mimeType, versionTag: e.eTag,
                    latitude: lat, longitude: lon, duration: duration,
                    cameraMake: e.photo?.cameraMake?.trimmingCharacters(in: .whitespacesAndNewlines),
                    cameraModel: e.photo?.cameraModel?.trimmingCharacters(in: .whitespacesAndNewlines),
                    focalLength: e.photo?.focalLength,
                    aperture: e.photo?.fNumber,
                    exposureTime: exposureTime,
                    iso: e.photo?.iso,
                    metadataVersion: 2))
            }
            await emit(batch)

            if let n = page.nextLink { next = URL(string: n) } else { next = nil; deltaLink = page.deltaLink }
        }
        return SyncOutcome(cursor: deltaLink, authoritativeRemoteIDs: nil)
    }

    // MARK: Thumbnails & originals

    func thumbnail(for item: MediaItem, account: Account, maxPixel: Int) async throws -> Data {
        let size = maxPixel <= 176 ? "medium" : "large"
        let url = URL(string: "\(graph)/me/drive/items/\(encode(item.remoteID))/thumbnails/0/\(size)/content")!
        let (data, _) = try await CloudHTTP(kind: kind, accountID: account.id).data(url)
        return data
    }

    func access(for item: MediaItem, account: Account) async throws -> MediaAccess {
        struct Meta: Decodable {
            let downloadUrl: String?
            enum CodingKeys: String, CodingKey { case downloadUrl = "@microsoft.graph.downloadUrl" }
        }
        let url = URL(string: "\(graph)/me/drive/items/\(encode(item.remoteID))")!
        let meta = try await CloudHTTP(kind: kind, accountID: account.id).json(Meta.self, url)
        guard let link = meta.downloadUrl, let direct = URL(string: link) else { throw GalleryError.badResponse }
        return MediaAccess(url: direct)       // pre-authenticated, no headers needed
    }

    private func encode(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
    }
}

// MARK: - Graph payloads

private struct FolderInfo: Decodable {
    struct Empty: Decodable {}
    struct Parent: Decodable { let id: String? }
    let name: String?
    let root: Empty?
    let parentReference: Parent?
}

private struct DeltaPage: Decodable {
    let value: [Entry]
    let nextLink: String?
    let deltaLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case nextLink = "@odata.nextLink"
        case deltaLink = "@odata.deltaLink"
    }

    struct Entry: Decodable {
        let id: String
        let name: String?
        let size: Int64?
        let eTag: String?
        let file: FileFacet?
        let image: Dimensions?
        let video: VideoFacet?
        let photo: Photo?
        let location: Location?
        let parentReference: Parent?
        let fileSystemInfo: FSInfo?
        let deleted: Deleted?

        struct FileFacet: Decodable { let mimeType: String? }
        struct Dimensions: Decodable { let width: Int?; let height: Int? }
        struct VideoFacet: Decodable { let width: Int?; let height: Int?; let duration: Int64? }
        struct Photo: Decodable {
            let takenDateTime: String?
            let cameraMake: String?
            let cameraModel: String?
            let fNumber: Double?
            let exposureDenominator: Double?
            let exposureNumerator: Double?
            let focalLength: Double?
            let iso: Int?
        }
        struct Location: Decodable { let latitude: Double?; let longitude: Double? }
        struct Parent: Decodable { let id: String? }
        struct FSInfo: Decodable { let createdDateTime: String? }
        struct Deleted: Decodable { let state: String? }
    }
}
