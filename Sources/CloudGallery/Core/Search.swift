import Foundation

/// Parsed search box text. Plain words match names, folders, cameras and places; `key:value` tokens add filters:
///   type:photo|video|live   is:favorite|live|screenshot   has:location|camera   year:2023
///   after:2024-01-31   before:2024-06-01   in:Camera   ext:heic   camera:iphone   place:tokyo
///   size:>5mb  size:<500kb  duration:>30s  duration:<10s
struct SearchQuery: Sendable, Equatable {
    var words: [String] = []
    var kind: MediaKind?
    var live = false
    var favorite = false
    var screenshot = false
    var hasLocation = false
    var hasCamera = false
    var year: Int?
    var after: Date?
    var before: Date?
    var folder: String?
    var ext: String?
    var camera: String?
    var lens: String?
    var place: String?
    var minSize: Int64?
    var maxSize: Int64?
    var minDuration: Double?
    var maxDuration: Double?

    var isEmpty: Bool { self == SearchQuery() }

    static let suggestions: [(token: String, hint: String)] = [
        ("type:photo", "Photos only"), ("type:video", "Videos only"), ("type:live", "Live Photos"),
        ("is:favorite", "Favorites"), ("is:screenshot", "Screenshots"),
        ("has:location", "Has a location"), ("has:camera", "Has camera info"),
        ("camera:iphone", "Camera model"), ("place:", "City or location"),
        ("year:\(Calendar.current.component(.year, from: .now))", "This year"),
        ("size:>10mb", "Larger than 10 MB"), ("duration:>30s", "Longer videos"),
        ("ext:heic", "HEIC files")
    ]

    static func parse(_ text: String) -> SearchQuery {
        var q = SearchQuery()
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")

        for raw in text.lowercased().split(whereSeparator: \.isWhitespace) {
            let token = String(raw)
            guard let colon = token.firstIndex(of: ":") else { q.words.append(token); continue }
            let key = String(token[..<colon])
            let value = String(token[token.index(after: colon)...])
            if value.isEmpty { q.words.append(token); continue }

            switch key {
            case "type", "kind":
                switch value {
                case "photo", "photos", "image": q.kind = .photo
                case "video", "videos", "movie": q.kind = .video
                case "live": q.live = true
                default: q.words.append(token)
                }
            case "is":
                switch value {
                case "favorite", "favorites", "fav": q.favorite = true
                case "live": q.live = true
                case "screenshot", "screenshots": q.screenshot = true
                default: q.words.append(token)
                }
            case "has":
                switch value {
                case "location", "gps", "place": q.hasLocation = true
                case "camera", "exif", "lens": q.hasCamera = true
                default: q.words.append(token)
                }
            case "year":
                if let y = Int(value) { q.year = y } else { q.words.append(token) }
            case "after": if let d = day.date(from: value) { q.after = d } else { q.words.append(token) }
            case "before": if let d = day.date(from: value) { q.before = d } else { q.words.append(token) }
            case "in", "folder": q.folder = value
            case "ext": q.ext = value.hasPrefix(".") ? String(value.dropFirst()) : value
            case "camera", "cam", "device": q.camera = value
            case "lens": q.lens = value
            case "place", "location", "loc": q.place = value
            case "size":
                if value.hasPrefix(">"), let n = bytes(String(value.dropFirst())) { q.minSize = n }
                else if value.hasPrefix("<"), let n = bytes(String(value.dropFirst())) { q.maxSize = n }
                else { q.words.append(token) }
            case "duration", "dur":
                if value.hasPrefix(">"), let s = seconds(String(value.dropFirst())) { q.minDuration = s }
                else if value.hasPrefix("<"), let s = seconds(String(value.dropFirst())) { q.maxDuration = s }
                else { q.words.append(token) }
            default:
                q.words.append(token)
            }
        }
        return q
    }

    private static func bytes(_ s: String) -> Int64? {
        let units: [(String, Double)] = [("gb", 1e9), ("mb", 1e6), ("kb", 1e3), ("b", 1)]
        for (suffix, mult) in units where s.hasSuffix(suffix) {
            if let n = Double(s.dropLast(suffix.count)) { return Int64(n * mult) }
        }
        return Double(s).map { Int64($0) }
    }

    private static func seconds(_ s: String) -> Double? {
        let units: [(String, Double)] = [("h", 3600), ("m", 60), ("s", 1)]
        for (suffix, mult) in units where s.hasSuffix(suffix) {
            if let n = Double(s.dropLast(suffix.count)) { return n * mult }
        }
        return Double(s)
    }

    func matches(
        _ item: MediaItem,
        isLive: Bool,
        isFavorite: Bool,
        placeName: String? = nil,
        calendar: Calendar = .current
    ) -> Bool {
        if let kind, item.kind != kind { return false }
        if live && !isLive { return false }
        if favorite && !isFavorite { return false }
        if screenshot {
            let n = item.name.lowercased()
            guard item.kind == .photo, n.hasPrefix("screenshot") || n.hasPrefix("screen shot") else { return false }
        }
        if hasLocation && !PlaceKey.isValid(item.latitude, item.longitude) && (item.locationName?.isEmpty ?? true) {
            return false
        }
        if hasCamera && (item.cameraMake?.isEmpty ?? true) && (item.cameraModel?.isEmpty ?? true) {
            return false
        }
        if let year, calendar.component(.year, from: item.date) != year { return false }
        if let after, item.date < after { return false }
        if let before, item.date >= before { return false }
        if let minSize, item.size < minSize { return false }
        if let maxSize, item.size > maxSize { return false }
        if let minDuration {
            guard let d = item.duration, d >= minDuration else { return false }
        }
        if let maxDuration {
            guard let d = item.duration, d <= maxDuration else { return false }
        }
        if let ext, (item.name as NSString).pathExtension.lowercased() != ext { return false }
        if let folder, !item.folder.lowercased().contains(folder) { return false }
        if let camera {
            let make = item.cameraMake?.lowercased() ?? ""
            let model = item.cameraModel?.lowercased() ?? ""
            let lensText = item.lensModel?.lowercased() ?? ""
            if !make.contains(camera) && !model.contains(camera) && !lensText.contains(camera) { return false }
        }
        if let lens {
            guard let l = item.lensModel?.lowercased(), l.contains(lens) else { return false }
        }
        if let place {
            let resolved = placeName?.lowercased() ?? ""
            let rawLoc = item.locationName?.lowercased() ?? ""
            if !resolved.contains(place) && !rawLoc.contains(place) { return false }
        }
        if !words.isEmpty {
            let name = item.name.lowercased()
            let path = item.folder.lowercased()
            let make = item.cameraMake?.lowercased() ?? ""
            let model = item.cameraModel?.lowercased() ?? ""
            let lensText = item.lensModel?.lowercased() ?? ""
            let rawLoc = item.locationName?.lowercased() ?? ""
            let resolved = placeName?.lowercased() ?? ""
            for w in words where !name.contains(w) && !path.contains(w)
                && !make.contains(w) && !model.contains(w) && !lensText.contains(w)
                && !rawLoc.contains(w) && !resolved.contains(w) {
                return false
            }
        }
        return true
    }
}
