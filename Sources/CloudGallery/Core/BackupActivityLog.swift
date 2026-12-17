import Foundation

/// Persistent rotating activity log for backups, offline caching, and drive verification.
actor BackupActivityLog {
    static let shared = BackupActivityLog()

    private let logURL: URL
    private let rotatedURL: URL
    private let maxBytes: Int64
    private let timestampStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    init(
        directory: URL = AppPaths.support,
        maxBytes: Int64 = 512 * 1024
    ) {
        self.logURL = directory.appendingPathComponent("backup_activity.log")
        self.rotatedURL = directory.appendingPathComponent("backup_activity.log.1")
        self.maxBytes = max(16 * 1024, maxBytes)
    }

    var fileURL: URL { logURL }

    func append(category: String, message: String) {
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        rotateIfNeeded()

        let stamp = timestampStyle.format(.now)
        let clean = message.replacingOccurrences(of: "\n", with: " ")
        let line = "[\(stamp)] [\(category)] \(clean)\n"
        guard let data = line.data(using: .utf8) else { return }

        if !FileManager.default.fileExists(atPath: logURL.path) {
            try? data.write(to: logURL, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    func readRecent(maxLines: Int = 300) -> String {
        let fm = FileManager.default
        var combined = ""
        if fm.fileExists(atPath: rotatedURL.path),
           let older = try? String(contentsOf: rotatedURL, encoding: .utf8) {
            combined += older
        }
        if fm.fileExists(atPath: logURL.path),
           let current = try? String(contentsOf: logURL, encoding: .utf8) {
            combined += current
        }
        guard !combined.isEmpty else { return "" }
        let lines = combined.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.filter { !$0.isEmpty }
        if trimmed.count <= maxLines {
            return trimmed.joined(separator: "\n")
        }
        return trimmed.suffix(maxLines).joined(separator: "\n")
    }

    func clear() {
        try? FileManager.default.removeItem(at: logURL)
        try? FileManager.default.removeItem(at: rotatedURL)
    }

    private func rotateIfNeeded() {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: logURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size >= maxBytes else {
            return
        }
        try? fm.removeItem(at: rotatedURL)
        try? fm.moveItem(at: logURL, to: rotatedURL)
    }
}
