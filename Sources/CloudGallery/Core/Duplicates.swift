import Foundation

struct DuplicateGroup: Identifiable, Sendable {
    let id: String
    let items: [MediaItem]          // best copy to keep first
    var reclaimableBytes: Int64 { items.dropFirst().reduce(0) { $0 + $1.size } }
}

/// Finds files that are almost certainly the same picture: identical kind, byte size and pixel
/// dimensions, plus either the same capture time or the same name once " copy" / "(1)" suffixes are removed.
/// Nothing is downloaded, so it works on stream-only sources too.
enum DuplicateFinder {
    static func find(_ items: [MediaItem]) -> [DuplicateGroup] {
        var parent = Array(0..<items.count)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        func union(_ a: Int, _ b: Int) { parent[root(a)] = root(b) }

        var byTime: [String: Int] = [:]
        var byName: [String: Int] = [:]
        for (i, item) in items.enumerated() where item.size > 0 {
            let base = "\(item.kind.rawValue)|\(item.size)|\(item.width ?? 0)x\(item.height ?? 0)"
            let tKey = base + "|t\(Int(item.date.timeIntervalSince1970))"
            let nKey = base + "|n" + normalizedName(item.name)
            if let j = byTime[tKey] { union(i, j) } else { byTime[tKey] = i }
            if let j = byName[nKey] { union(i, j) } else { byName[nKey] = i }
        }

        var groups: [Int: [MediaItem]] = [:]
        for (i, item) in items.enumerated() { groups[root(i), default: []].append(item) }

        return groups.values.filter { $0.count > 1 }.map { members in
            // Keep the earliest-dated copy, preferring the shallower folder.
            let sorted = members.sorted {
                $0.date != $1.date ? $0.date < $1.date
                    : ($0.folder.count != $1.folder.count ? $0.folder.count < $1.folder.count : $0.id < $1.id)
            }
            return DuplicateGroup(id: sorted[0].id, items: sorted)
        }.sorted { $0.reclaimableBytes > $1.reclaimableBytes }
    }

    private static func normalizedName(_ name: String) -> String {
        var base = (name as NSString).deletingPathExtension.lowercased()
        let ext = (name as NSString).pathExtension.lowercased()
        for suffix in [" copy", " - copy", "_copy", " edited", "-edited"] where base.hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
        }
        if let range = base.range(of: #"[ _-]?\(?\d{1,2}\)?$"#, options: .regularExpression), range.lowerBound != base.startIndex {
            base = String(base[..<range.lowerBound])
        }
        return base + "." + ext
    }
}

struct UserAlbum: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var name: String
    var itemIDs: [String] = []
    var created = Date()
}
