import Foundation

/// Google Drive v3. First sync lists every image/video; later syncs replay the `changes` feed.
struct GoogleDriveProvider: CloudProvider {
    var kind: ProviderKind { .googleDrive }
    private let api = "https://www.googleapis.com/drive/v3"

    private static let fileFields =
        "id,name,mimeType,size,createdTime,modifiedTime,trashed,parents,md5Checksum," +
        "imageMediaMetadata(width,height,time,location(latitude,longitude),cameraMake,cameraModel,focalLength,aperture,exposureTime,isoSpeed,lens)," +
        "videoMediaMetadata(width,height,durationMillis)"

    // MARK: Connect

    func connect() async throws -> Account {
        guard let config = kind.oauth, config.isConfigured else { throw GalleryError.notConfigured(kind) }
        let token = try await OAuthFlow.authorize(config)

        struct About: Decodable {
            struct User: Decodable {
                let displayName: String?
                let emailAddress: String?
                let permissionId: String?
            }
            let user: User
        }
        var c = URLComponents(string: "\(api)/about")!
        c.queryItems = [URLQueryItem(name: "fields", value: "user(displayName,emailAddress,permissionId)")]
        let data = try await bearerRequest(c.url!, token: token.accessToken)
        let about = try JSONDecoder().decode(About.self, from: data)

        let id = "\(kind.rawValue):\(about.user.permissionId ?? about.user.emailAddress ?? UUID().uuidString)"
        try await TokenManager.shared.store(token, accountID: id)
        return Account(
            id: id, kind: kind,
            displayName: about.user.displayName ?? about.user.emailAddress ?? "Google Drive",
            detail: about.user.emailAddress, rootPath: nil, addedAt: .now)
    }

    // MARK: Sync

    func sync(account: Account, cursor: String?, emit: SyncEmit) async throws -> SyncOutcome {
        let http = CloudHTTP(kind: kind, accountID: account.id)
        let resolver = FolderPathResolver()
        let api = self.api

        let fetchFolder: FolderPathResolver.Fetch = { id in
            var c = URLComponents(string: "\(api)/files/\(id)")!
            c.queryItems = [URLQueryItem(name: "fields", value: "id,name,parents")]
            let f = try await http.json(DriveFile.self, c.url!)
            guard let parent = f.parents?.first else { return ("", nil) }   // "My Drive" root
            return (f.name ?? "", parent)
        }

        func makeItem(_ f: DriveFile) async -> MediaItem? {
            guard let name = f.name,
                  let mediaKind = MediaTypes.kind(name: name, mime: f.mimeType),
                  f.mimeType?.hasPrefix("application/vnd.google-apps") != true else { return nil }

            let date = f.imageMediaMetadata?.time.flatMap(DateParsing.exifDate)
                ?? f.createdTime.flatMap(DateParsing.iso)
                ?? f.modifiedTime.flatMap(DateParsing.iso)
                ?? .now
            let w = f.imageMediaMetadata?.width ?? f.videoMediaMetadata?.width
            let h = f.imageMediaMetadata?.height ?? f.videoMediaMetadata?.height
            let imgMeta = f.imageMediaMetadata
            let lat = PlaceKey.isValid(imgMeta?.location?.latitude, imgMeta?.location?.longitude) ? imgMeta?.location?.latitude : nil
            let lon = lat != nil ? imgMeta?.location?.longitude : nil
            let duration: Double? = f.videoMediaMetadata?.durationMillis.flatMap { $0.value > 0 ? Double($0.value) / 1000.0 : nil }
            var folder = ""
            if let parent = f.parents?.first { folder = await resolver.path(for: parent, fetch: fetchFolder) }

            return MediaItem(
                id: MediaItem.makeID(accountID: account.id, remoteID: f.id),
                accountID: account.id, remoteID: f.id, name: name, kind: mediaKind, date: date,
                size: Int64(f.size ?? "") ?? 0, width: w, height: h, folder: folder,
                mimeType: f.mimeType, versionTag: f.md5Checksum ?? f.modifiedTime,
                latitude: lat, longitude: lon, duration: duration,
                cameraMake: imgMeta?.cameraMake?.trimmingCharacters(in: .whitespacesAndNewlines),
                cameraModel: imgMeta?.cameraModel?.trimmingCharacters(in: .whitespacesAndNewlines),
                lensModel: imgMeta?.lens?.trimmingCharacters(in: .whitespacesAndNewlines),
                focalLength: imgMeta?.focalLength,
                aperture: imgMeta?.aperture,
                exposureTime: imgMeta?.exposureTime,
                iso: imgMeta?.isoSpeed,
                metadataVersion: 2)
        }

        // Incremental: replay the change feed.
        if let cursor {
            var pageToken: String? = cursor
            var newStart: String?
            while let token = pageToken {
                try Task.checkCancellation()
                var c = URLComponents(string: "\(api)/changes")!
                c.queryItems = [
                    URLQueryItem(name: "pageToken", value: token),
                    URLQueryItem(name: "pageSize", value: "500"),
                    URLQueryItem(name: "includeRemoved", value: "true"),
                    URLQueryItem(name: "fields",
                                 value: "nextPageToken,newStartPageToken,changes(fileId,removed,file(\(Self.fileFields)))")
                ]
                let page = try await http.json(ChangeList.self, c.url!)

                var batch = SyncBatch()
                for change in page.changes ?? [] {
                    guard let fileID = change.fileId else { continue }
                    if change.removed == true || change.file == nil || change.file?.trashed == true {
                        batch.deletedRemoteIDs.append(fileID)
                    } else if let file = change.file, let item = await makeItem(file) {
                        batch.upserts.append(item)
                    }
                }
                await emit(batch)
                pageToken = page.nextPageToken
                if pageToken == nil { newStart = page.newStartPageToken }
            }
            return SyncOutcome(cursor: newStart ?? cursor, authoritativeRemoteIDs: nil)
        }

        // Full listing. Grab the change token first so nothing is missed between the two phases.
        var startURL = URLComponents(string: "\(api)/changes/startPageToken")!
        startURL.queryItems = [URLQueryItem(name: "fields", value: "startPageToken")]
        let start = try await http.json(StartToken.self, startURL.url!).startPageToken

        var pageToken: String?
        repeat {
            try Task.checkCancellation()
            var c = URLComponents(string: "\(api)/files")!
            var q = [
                URLQueryItem(name: "q",
                             value: "trashed=false and (mimeType contains 'image/' or mimeType contains 'video/')"),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(\(Self.fileFields))")
            ]
            if let pageToken { q.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            c.queryItems = q

            let page = try await http.json(FileList.self, c.url!)
            var batch = SyncBatch()
            for f in page.files ?? [] {
                if let item = await makeItem(f) { batch.upserts.append(item) }
            }
            await emit(batch)
            pageToken = page.nextPageToken
        } while pageToken != nil

        return SyncOutcome(cursor: start, authoritativeRemoteIDs: nil)
    }

    // MARK: Thumbnails & originals

    func thumbnail(for item: MediaItem, account: Account, maxPixel: Int) async throws -> Data {
        let http = CloudHTTP(kind: kind, accountID: account.id)
        var c = URLComponents(string: "\(api)/files/\(item.remoteID)")!
        c.queryItems = [URLQueryItem(name: "fields", value: "thumbnailLink")]
        struct T: Decodable { let thumbnailLink: String? }
        let t = try await http.json(T.self, c.url!)
        guard var link = t.thumbnailLink else { throw GalleryError.unsupported("No thumbnail available.") }

        if let range = link.range(of: "=s\\d+$", options: .regularExpression) {
            link.replaceSubrange(range, with: "=s\(maxPixel)")
        }
        guard let url = URL(string: link) else { throw GalleryError.badResponse }
        let (data, _) = try await http.data(url)
        return data
    }

    func access(for item: MediaItem, account: Account) async throws -> MediaAccess {
        let auth = try await CloudHTTP(kind: kind, accountID: account.id).authorizationHeader()
        let url = URL(string: "\(api)/files/\(item.remoteID)?alt=media")!
        return MediaAccess(url: url, headers: ["Authorization": auth])
    }
}

// MARK: - Drive payloads

private struct DriveFile: Decodable {
    let id: String
    let name: String?
    let mimeType: String?
    let size: String?
    let createdTime: String?
    let modifiedTime: String?
    let trashed: Bool?
    let parents: [String]?
    let md5Checksum: String?
    let imageMediaMetadata: ImageMeta?
    let videoMediaMetadata: VideoMeta?

    struct ImageMeta: Decodable {
        struct Location: Decodable { let latitude: Double?; let longitude: Double? }
        let width: Int?
        let height: Int?
        let time: String?
        let location: Location?
        let cameraMake: String?
        let cameraModel: String?
        let focalLength: Double?
        let aperture: Double?
        let exposureTime: Double?
        let isoSpeed: Int?
        let lens: String?
    }
    struct VideoMeta: Decodable {
        let width: Int?
        let height: Int?
        let durationMillis: StringOrInt64?
    }
}

private struct StringOrInt64: Decodable {
    let value: Int64
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let n = try? container.decode(Int64.self) {
            value = n
        } else if let s = try? container.decode(String.self), let n = Int64(s) {
            value = n
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected Int64 or numeric String")
        }
    }
}

private struct FileList: Decodable {
    let files: [DriveFile]?
    let nextPageToken: String?
}

private struct ChangeList: Decodable {
    struct Change: Decodable {
        let fileId: String?
        let removed: Bool?
        let file: DriveFile?
    }
    let changes: [Change]?
    let nextPageToken: String?
    let newStartPageToken: String?
}

private struct StartToken: Decodable { let startPageToken: String }
