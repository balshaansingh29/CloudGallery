import AppKit
import CryptoKit
import Foundation
import Observation

struct AppRelease: Sendable, Equatable, Identifiable {
    var id: String { version }
    let version: String
    let tagName: String
    let title: String
    let notes: String
    let releasePageURL: URL
    let downloadURL: URL?
    let assetName: String
    let assetSize: Int64
    let sha256Digest: String?
    let publishedAt: Date?
}

enum UpdaterSheet: String, Identifiable {
    case update
    case changelog
    var id: String { rawValue }
}

enum UpdaterSheetHost {
    case main
    case settings
}

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate(lastChecked: Date)
    case available(AppRelease)
    case downloading(AppRelease, progress: Double)
    case verifying(AppRelease)
    case installing(AppRelease)
    case error(String)

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }
}

@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()
    static let repoSlug = "balshaansingh29/CloudGallery"
    static let fallbackVersion = "1.3.1"

    var state: UpdateState = .idle
    var activeSheet: UpdaterSheet?
    var sheetHost: UpdaterSheetHost = .main
    var availableRelease: AppRelease?
    var pendingInstallConfirmation: AppRelease?
    var returnToUpdateAfterChangelog = false
    var isPostUpdateChangelog = false
    var updatedFromVersion: String?

    var releaseHistory: [AppRelease] = []
    var isLoadingChangelog = false
    var changelogError: String?

    @ObservationIgnored weak var mainWindow: NSWindow?
    @ObservationIgnored weak var settingsWindow: NSWindow?
    @ObservationIgnored private var hasCheckedOnLaunch = false
    @ObservationIgnored private var pendingPostUpdateChangelog = false

    var showUpdateSheet: Bool {
        get { activeSheet == .update }
        set {
            if newValue {
                presentSheet(.update)
            } else if activeSheet == .update {
                activeSheet = nil
            }
        }
    }

    var autoCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCheckEnabled, forKey: Keys.autoCheck) }
    }

    var askBeforeUpdating: Bool {
        didSet { UserDefaults.standard.set(askBeforeUpdating, forKey: Keys.askBeforeUpdating) }
    }

    var autoInstallEnabled: Bool {
        didSet { UserDefaults.standard.set(autoInstallEnabled, forKey: Keys.autoInstall) }
    }

    var lastCheckedDate: Date? {
        didSet { UserDefaults.standard.set(lastCheckedDate, forKey: Keys.lastChecked) }
    }

    var skippedVersion: String? {
        didSet { UserDefaults.standard.set(skippedVersion, forKey: Keys.skippedVersion) }
    }

    var currentVersion: String {
        Self.resolveCurrentVersion()
    }

    private static func resolveCurrentVersion() -> String {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? fallbackVersion : trimmed
    }

    private var activeTask: Task<Void, Never>?

    private enum Keys {
        static let autoCheck = "updater.autoCheck"
        static let askBeforeUpdating = "updater.askBeforeUpdating"
        static let autoInstall = "updater.autoInstall"
        static let lastChecked = "updater.lastChecked"
        static let skippedVersion = "updater.skippedVersion"
        static let lastLaunchedVersion = "updater.lastLaunchedVersion"
    }

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.autoCheck) == nil {
            defaults.set(true, forKey: Keys.autoCheck)
        }
        if defaults.object(forKey: Keys.askBeforeUpdating) == nil {
            defaults.set(true, forKey: Keys.askBeforeUpdating)
        }
        self.autoCheckEnabled = defaults.bool(forKey: Keys.autoCheck)
        self.askBeforeUpdating = defaults.bool(forKey: Keys.askBeforeUpdating)
        self.autoInstallEnabled = defaults.bool(forKey: Keys.autoInstall)
        self.lastCheckedDate = defaults.object(forKey: Keys.lastChecked) as? Date
        self.skippedVersion = defaults.string(forKey: Keys.skippedVersion)

        let current = Self.resolveCurrentVersion()
        let previous = defaults.string(forKey: Keys.lastLaunchedVersion)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let previous, !previous.isEmpty {
            if Self.isVersion(current, newerThan: previous) {
                self.updatedFromVersion = previous
                self.pendingPostUpdateChangelog = true
            }
        } else if defaults.bool(forKey: "hasCompletedOnboarding") || defaults.object(forKey: Keys.lastChecked) != nil {
            self.updatedFromVersion = nil
            self.pendingPostUpdateChangelog = true
        }
        defaults.set(current, forKey: Keys.lastLaunchedVersion)
    }

    func presentSheet(_ sheet: UpdaterSheet, preferredHost: UpdaterSheetHost? = nil) {
        let host: UpdaterSheetHost
        if let preferredHost {
            host = preferredHost
        } else if settingsWindow?.isVisible == true && settingsWindow?.isKeyWindow == true {
            host = .settings
        } else if mainWindow != nil {
            host = .main
        } else if settingsWindow?.isVisible == true {
            host = .settings
        } else {
            host = .main
        }

        NSApp.activate(ignoringOtherApps: true)
        if let win = (host == .settings ? settingsWindow : mainWindow) {
            if win.isMiniaturized { win.deminiaturize(nil) }
            if !win.isVisible || !win.isKeyWindow {
                win.makeKeyAndOrderFront(nil)
            }
        }

        if sheet == .changelog && activeSheet == .update {
            returnToUpdateAfterChangelog = true
        } else if sheet == .update {
            returnToUpdateAfterChangelog = false
            isPostUpdateChangelog = false
        }

        sheetHost = host
        activeSheet = sheet
    }

    func dismissSheet() {
        activeSheet = nil
        returnToUpdateAfterChangelog = false
        isPostUpdateChangelog = false
    }

    func presentChangelog(from host: UpdaterSheetHost? = nil, isPostUpdate: Bool = false) {
        isPostUpdateChangelog = isPostUpdate
        presentSheet(.changelog, preferredHost: host)
        if (releaseHistory.isEmpty || changelogError != nil) && !isLoadingChangelog {
            Task { await loadChangelog(force: releaseHistory.isEmpty) }
        }
    }

    func checkOnLaunchIfNeeded() async {
        guard !hasCheckedOnLaunch else { return }
        hasCheckedOnLaunch = true
        if mainWindow == nil {
            try? await Task.sleep(for: .milliseconds(450))
        }

        let showPostUpdate = pendingPostUpdateChangelog
        pendingPostUpdateChangelog = false

        if autoCheckEnabled {
            await checkForUpdates(userInitiated: false, from: .main)
        }

        if showPostUpdate && activeSheet == nil && !state.isBusy {
            presentChangelog(from: .main, isPostUpdate: true)
        }
    }

    func checkForUpdates(userInitiated: Bool, from host: UpdaterSheetHost? = nil) async {
        guard !state.isBusy else {
            if userInitiated { presentSheet(.update, preferredHost: host) }
            return
        }

        if userInitiated {
            state = .checking
            presentSheet(.update, preferredHost: host)
        }

        do {
            let release = try await fetchLatestRelease()
            let now = Date()
            lastCheckedDate = now

            if let release, Self.isVersion(release.version, newerThan: currentVersion) {
                availableRelease = release
                state = .available(release)

                if autoInstallEnabled && !askBeforeUpdating && !userInitiated {
                    await downloadAndInstall(release)
                } else if userInitiated || skippedVersion != release.version {
                    presentSheet(.update, preferredHost: host)
                }
            } else {
                availableRelease = nil
                state = .upToDate(lastChecked: now)
                if userInitiated {
                    presentSheet(.update, preferredHost: host)
                }
            }
        } catch {
            if userInitiated {
                state = .error(error.localizedDescription)
                presentSheet(.update, preferredHost: host)
            }
        }
    }

    func requestInstall(_ release: AppRelease, from host: UpdaterSheetHost? = nil) {
        guard !state.isBusy else {
            presentSheet(.update, preferredHost: host)
            return
        }
        if askBeforeUpdating {
            if activeSheet == nil {
                sheetHost = host ?? (settingsWindow?.isKeyWindow == true ? .settings : .main)
            }
            pendingInstallConfirmation = release
        } else {
            presentSheet(.update, preferredHost: host)
            Task { await downloadAndInstall(release) }
        }
    }

    func confirmPendingInstall() {
        guard let release = pendingInstallConfirmation else { return }
        pendingInstallConfirmation = nil
        presentSheet(.update, preferredHost: sheetHost)
        Task { await downloadAndInstall(release) }
    }

    func skip(_ release: AppRelease) {
        skippedVersion = release.version
        if activeSheet == .update {
            activeSheet = nil
            returnToUpdateAfterChangelog = false
        }
    }

    func loadChangelog(force: Bool = false) async {
        if isLoadingChangelog { return }
        if !force && !releaseHistory.isEmpty { return }
        isLoadingChangelog = true
        changelogError = nil
        defer { isLoadingChangelog = false }

        do {
            let releases = try await fetchReleaseHistory()
            releaseHistory = releases
        } catch {
            changelogError = error.localizedDescription
        }
    }

    func downloadAndInstall(_ release: AppRelease) async {
        guard activeTask == nil else { return }
        guard let downloadURL = release.downloadURL else {
            state = .error("This release does not include a downloadable macOS app archive.")
            presentSheet(.update, preferredHost: sheetHost)
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.activeTask = nil }

            do {
                self.state = .downloading(release, progress: 0)
                let workDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("CloudGalleryUpdate-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

                let archiveURL = workDir.appendingPathComponent(release.assetName)
                try await UpdateDownloader.download(from: downloadURL, to: archiveURL) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.state = .downloading(release, progress: progress)
                    }
                }

                self.state = .verifying(release)
                try await Task.detached(priority: .userInitiated) {
                    try Self.verifyArchive(at: archiveURL, expectedDigest: release.sha256Digest)
                }.value

                self.state = .installing(release)
                let stagedApp = try await Task.detached(priority: .userInitiated) {
                    try Self.extractApp(from: archiveURL, in: workDir)
                }.value

                let targetApp = Self.targetApplicationURL()
                let staleApps = Self.staleApplicationsToRemove(excluding: targetApp)
                try Self.launchSwapAndRelaunch(
                    stagedApp: stagedApp,
                    targetApp: targetApp,
                    staleApps: staleApps,
                    workDir: workDir
                )

                self.activeSheet = nil
                self.pendingInstallConfirmation = nil
                NSApp.terminate(nil)
            } catch {
                if !Task.isCancelled {
                    self.state = .error(error.localizedDescription)
                    self.presentSheet(.update, preferredHost: self.sheetHost)
                }
            }
        }
        activeTask = task
        await task.value
    }

    func cancelActiveDownload() {
        activeTask?.cancel()
        activeTask = nil
        if let release = availableRelease {
            state = .available(release)
        } else {
            state = .idle
        }
    }

    // MARK: - GitHub Releases API

    private func fetchLatestRelease() async throws -> AppRelease? {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(Self.repoSlug)/releases/latest") else {
            throw UpdateError.invalidURL
        }

        let data = try await fetchGitHubData(from: apiURL, allowNotFound: true)
        guard let data else { return nil }

        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        if payload.draft || payload.prerelease {
            return nil
        }

        return Self.parseRelease(payload, requireDownloadAsset: true)
    }

    private func fetchReleaseHistory() async throws -> [AppRelease] {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(Self.repoSlug)/releases?per_page=25") else {
            throw UpdateError.invalidURL
        }

        let data = try await fetchGitHubData(from: apiURL, allowNotFound: true)
        guard let data else { return [] }

        let payloads = try JSONDecoder().decode([GitHubReleasePayload].self, from: data)
        return payloads
            .filter { !$0.draft }
            .compactMap { Self.parseRelease($0, requireDownloadAsset: false) }
    }

    private func fetchGitHubData(from apiURL: URL, allowNotFound: Bool) async throws -> Data? {
        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("CloudGallery/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.badResponse
        }

        if allowNotFound && http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UpdateError.httpStatus(http.statusCode)
        }
        return data
    }

    private static func parseRelease(_ payload: GitHubReleasePayload, requireDownloadAsset: Bool) -> AppRelease? {
        let asset = payload.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") })
            ?? payload.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
        let downloadURL = asset.flatMap { URL(string: $0.browserDownloadUrl) }

        if requireDownloadAsset && (asset == nil || downloadURL == nil) {
            return nil
        }
        guard let pageURL = URL(string: payload.htmlUrl) else {
            return nil
        }

        let normalizedVersion = Self.normalizeVersion(payload.tagName)
        let digest = asset?.digest.flatMap { raw -> String? in
            raw.lowercased().hasPrefix("sha256:") ? String(raw.dropFirst("sha256:".count)) : nil
        }

        return AppRelease(
            version: normalizedVersion,
            tagName: payload.tagName,
            title: payload.name?.isEmpty == false ? payload.name! : "Cloud Gallery \(normalizedVersion)",
            notes: payload.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            releasePageURL: pageURL,
            downloadURL: downloadURL,
            assetName: asset?.name ?? "",
            assetSize: asset?.size ?? 0,
            sha256Digest: digest,
            publishedAt: payload.publishedAt.flatMap { DateParsing.iso($0) }
        )
    }

    // MARK: - Version Comparison

    static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = parseVersion(candidate)
        let b = parseVersion(current)
        let count = max(a.numbers.count, b.numbers.count)
        for idx in 0..<count {
            let av = idx < a.numbers.count ? a.numbers[idx] : 0
            let bv = idx < b.numbers.count ? b.numbers[idx] : 0
            if av != bv { return av > bv }
        }
        if a.preRelease == nil && b.preRelease != nil { return true }
        if a.preRelease != nil && b.preRelease == nil { return false }
        if let ap = a.preRelease, let bp = b.preRelease {
            return ap.compare(bp, options: .numeric) == .orderedDescending
        }
        return false
    }

    private static func parseVersion(_ raw: String) -> (numbers: [Int], preRelease: String?) {
        let clean = normalizeVersion(raw)
        let parts = clean.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true)
        let core = parts.first.map(String.init) ?? clean
        let pre = parts.count > 1 ? String(parts[1]) : nil
        let nums = core.split(separator: ".").map { Int($0) ?? 0 }
        return (nums, pre)
    }

    // MARK: - Verification, Extraction & Install

    nonisolated private static func verifyArchive(at url: URL, expectedDigest: String?) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw UpdateError.emptyDownload }

        if let expectedDigest, !expectedDigest.isEmpty {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual.caseInsensitiveCompare(expectedDigest) == .orderedSame else {
                throw UpdateError.checksumMismatch
            }
        }
    }

    nonisolated private static func extractApp(from archiveURL: URL, in workDir: URL) throws -> URL {
        let stagedDir = workDir.appendingPathComponent("staged", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)

        let ext = archiveURL.pathExtension.lowercased()
        if ext == "dmg" {
            let mountPoint = workDir.appendingPathComponent("mount", isDirectory: true)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            try runTool("/usr/bin/hdiutil", args: [
                "attach", archiveURL.path,
                "-nobrowse", "-readonly", "-noverify",
                "-mountpoint", mountPoint.path
            ])
            defer {
                _ = try? runTool("/usr/bin/hdiutil", args: ["detach", mountPoint.path, "-quiet", "-force"])
            }

            let sourceApp = try findAppBundle(in: mountPoint)
            let destApp = stagedDir.appendingPathComponent(sourceApp.lastPathComponent)
            try runTool("/usr/bin/ditto", args: [sourceApp.path, destApp.path])
            _ = try? runTool("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", destApp.path])
            return destApp
        } else if ext == "zip" {
            let unpackDir = workDir.appendingPathComponent("unpack", isDirectory: true)
            try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)
            try runTool("/usr/bin/ditto", args: ["-xk", archiveURL.path, unpackDir.path])
            let sourceApp = try findAppBundle(in: unpackDir)
            let destApp = stagedDir.appendingPathComponent(sourceApp.lastPathComponent)
            try runTool("/usr/bin/ditto", args: [sourceApp.path, destApp.path])
            _ = try? runTool("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", destApp.path])
            return destApp
        } else {
            throw UpdateError.unsupportedArchive
        }
    }

    nonisolated private static func findAppBundle(in directory: URL) throws -> URL {
        let items = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        if let exact = items.first(where: { $0.lastPathComponent == "CloudGallery.app" }) {
            return exact
        }
        if let anyApp = items.first(where: { $0.pathExtension.lowercased() == "app" }) {
            return anyApp
        }
        throw UpdateError.missingAppBundle
    }

    private static func preferredSystemOrUserApplicationsTarget() -> URL {
        let fm = FileManager.default
        let systemApps = URL(fileURLWithPath: "/Applications/CloudGallery.app")
        if fm.fileExists(atPath: systemApps.path) || fm.isWritableFile(atPath: "/Applications") {
            return systemApps
        }
        let userApps = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        try? fm.createDirectory(at: userApps, withIntermediateDirectories: true)
        return userApps.appendingPathComponent("CloudGallery.app")
    }

    private static func isSourceCheckoutBundle(_ bundleURL: URL) -> Bool {
        let fm = FileManager.default
        let parent = bundleURL.deletingLastPathComponent()
        return fm.fileExists(atPath: parent.appendingPathComponent("Package.swift").path)
            || fm.fileExists(atPath: parent.appendingPathComponent(".git").path)
    }

    private static func isEphemeralOrManagedLocation(_ bundleURL: URL) -> Bool {
        let path = bundleURL.standardizedFileURL.path
        if path.hasPrefix("/Volumes/")
            || path.contains("/AppTranslocation/")
            || path.hasPrefix("/opt/homebrew/")
            || path.hasPrefix("/usr/local/Cellar/") {
            return true
        }
        let tempPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        if path.hasPrefix(tempPath) || path.hasPrefix("/private/var/folders/") || path.hasPrefix("/tmp/") {
            return true
        }
        if let values = try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true {
            return true
        }
        return false
    }

    private static func isInsideApplicationsFolder(_ bundleURL: URL) -> Bool {
        let parentPath = bundleURL.deletingLastPathComponent().standardizedFileURL.path
        let userAppsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .standardizedFileURL.path
        return parentPath == "/Applications" || parentPath == userAppsPath
    }

    private static func isCloudGalleryBundle(at url: URL) -> Bool {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        if let dict = NSDictionary(contentsOf: plistURL),
           let bundleID = dict["CFBundleIdentifier"] as? String {
            return bundleID == "com.cloudgallery.app"
        }
        return false
    }

    private static func isBundleDeletableWithoutElevation(_ url: URL) -> Bool {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path) else { return false }
        guard fm.fileExists(atPath: url.path) else { return true }
        guard fm.isDeletableFile(atPath: url.path) else { return false }
        let probePaths = [
            url.path,
            url.appendingPathComponent("Contents").path,
            url.appendingPathComponent("Contents/MacOS").path,
            url.appendingPathComponent("Contents/MacOS/CloudGallery").path,
            url.appendingPathComponent("Contents/Info.plist").path,
        ]
        for path in probePaths where fm.fileExists(atPath: path) {
            if !fm.isWritableFile(atPath: path) {
                return false
            }
        }
        return true
    }

    private static func targetApplicationURL() -> URL {
        let current = Bundle.main.bundleURL
        guard current.pathExtension.lowercased() == "app" else {
            return preferredSystemOrUserApplicationsTarget()
        }
        if isEphemeralOrManagedLocation(current) {
            return preferredSystemOrUserApplicationsTarget()
        }
        if isSourceCheckoutBundle(current) {
            return current
        }
        if !isInsideApplicationsFolder(current) {
            return preferredSystemOrUserApplicationsTarget()
        }
        let systemApps = URL(fileURLWithPath: "/Applications/CloudGallery.app")
        if current.standardizedFileURL.path != systemApps.path,
           FileManager.default.fileExists(atPath: systemApps.path) {
            return systemApps
        }
        return current
    }

    private static func staleApplicationsToRemove(excluding targetApp: URL) -> [URL] {
        let fm = FileManager.default
        let targetPath = targetApp.standardizedFileURL.path
        var results: [URL] = []
        var seen: Set<String> = [targetPath]

        let appDirs = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        ]
        for dir in appDirs {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                let stdPath = entry.standardizedFileURL.path
                guard seen.insert(stdPath).inserted else { continue }
                if isCloudGalleryBundle(at: entry) {
                    results.append(entry)
                }
            }
        }

        let current = Bundle.main.bundleURL
        if current.pathExtension.lowercased() == "app",
           !isEphemeralOrManagedLocation(current),
           !isSourceCheckoutBundle(current) {
            let currentPath = current.standardizedFileURL.path
            if seen.insert(currentPath).inserted, isCloudGalleryBundle(at: current) {
                results.append(current)
            }
        }

        return results
    }

    private static func launchSwapAndRelaunch(
        stagedApp: URL,
        targetApp: URL,
        staleApps: [URL],
        workDir: URL
    ) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let userUID = getuid()
        let parentDir = targetApp.deletingLastPathComponent()
        let removalPaths = [targetApp] + staleApps
        let needsElevation = !FileManager.default.isWritableFile(atPath: parentDir.path)
            || removalPaths.contains { !isBundleDeletableWithoutElevation($0) }

        let cleanupFileURL = workDir.appendingPathComponent("cleanup-paths.txt")
        let cleanupText = staleApps.map(\.path).joined(separator: "\n")
        try cleanupText.write(to: cleanupFileURL, atomically: true, encoding: .utf8)

        let scriptURL = workDir.appendingPathComponent("install-update.sh")
        let script = """
        #!/bin/sh
        PID="$1"
        SRC="$2"
        DST="$3"
        WORK="$4"
        CLEANUP_FILE="$5"
        TARGET_UID="$6"

        i=0
        while kill -0 "$PID" 2>/dev/null && [ $i -lt 80 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$PID" 2>/dev/null; then
            kill -TERM "$PID" 2>/dev/null || true
            j=0
            while kill -0 "$PID" 2>/dev/null && [ $j -lt 20 ]; do
                sleep 0.1
                j=$((j + 1))
            done
        fi
        if kill -0 "$PID" 2>/dev/null; then
            kill -KILL "$PID" 2>/dev/null || true
            sleep 0.2
        fi

        remove_bundle() {
            TARGET="$1"
            [ -n "$TARGET" ] || return 0
            if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
                /usr/bin/chflags -R nouchg "$TARGET" 2>/dev/null || true
                /bin/chmod -R u+rwX "$TARGET" 2>/dev/null || true
                /bin/rm -rf "$TARGET" 2>/dev/null || true
            fi
        }

        quit_bundle_processes() {
            BUNDLE_PATH="$1"
            [ -n "$BUNDLE_PATH" ] || return 0
            EXEC_PREFIX="${BUNDLE_PATH}/Contents/MacOS/"
            for P in $(/usr/bin/pgrep -f "$EXEC_PREFIX" 2>/dev/null); do
                [ "$P" = "$$" ] && continue
                kill -TERM "$P" 2>/dev/null || true
            done
            sleep 0.2
            for P in $(/usr/bin/pgrep -f "$EXEC_PREFIX" 2>/dev/null); do
                [ "$P" = "$$" ] && continue
                kill -KILL "$P" 2>/dev/null || true
            done
        }

        quit_bundle_processes "$DST"
        if [ -f "$CLEANUP_FILE" ]; then
            while IFS= read -r EXTRA || [ -n "$EXTRA" ]; do
                [ -n "$EXTRA" ] || continue
                quit_bundle_processes "$EXTRA"
            done < "$CLEANUP_FILE"
        fi

        DST_DIR="$(dirname "$DST")"
        mkdir -p "$DST_DIR"
        STAGED="${DST_DIR}/.CloudGallery.app.new.$$"
        BACKUP="${DST_DIR}/.CloudGallery.app.backup.$$"
        remove_bundle "$STAGED"
        remove_bundle "$BACKUP"

        if ! /usr/bin/ditto "$SRC" "$STAGED"; then
            remove_bundle "$STAGED"
            rm -rf "$WORK"
            exit 1
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$STAGED" 2>/dev/null || true

        if [ -e "$DST" ] || [ -L "$DST" ]; then
            if ! /bin/mv -f "$DST" "$BACKUP"; then
                remove_bundle "$STAGED"
                rm -rf "$WORK"
                exit 1
            fi
        fi

        if /bin/mv -f "$STAGED" "$DST"; then
            remove_bundle "$BACKUP"
            for LEFT in "${DST_DIR}"/.CloudGallery.app.backup.* "${DST_DIR}"/.CloudGallery.app.new.*; do
                [ -e "$LEFT" ] || continue
                remove_bundle "$LEFT"
            done
            if [ -f "$CLEANUP_FILE" ]; then
                while IFS= read -r EXTRA || [ -n "$EXTRA" ]; do
                    [ -n "$EXTRA" ] || continue
                    [ "$EXTRA" = "$DST" ] && continue
                    remove_bundle "$EXTRA"
                done < "$CLEANUP_FILE"
            fi
            /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DST" >/dev/null 2>&1 || true
            if [ "$(id -u)" -eq 0 ] && [ -n "$TARGET_UID" ]; then
                /bin/launchctl asuser "$TARGET_UID" /usr/bin/open -n "$DST"
            else
                /usr/bin/open -n "$DST"
            fi
        else
            [ -e "$BACKUP" ] && [ ! -e "$DST" ] && /bin/mv -f "$BACKUP" "$DST"
            remove_bundle "$STAGED"
            rm -rf "$WORK"
            exit 1
        fi
        rm -rf "$WORK"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        if needsElevation {
            let escaped = [scriptURL.path, "\(pid)", stagedApp.path, targetApp.path, workDir.path, cleanupFileURL.path, "\(userUID)"]
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: " ")
            let appleScriptSource = "do shell script \"nohup /bin/sh \(escaped) </dev/null >/dev/null 2>&1 &\" with administrator privileges"
            var errorInfo: NSDictionary?
            guard let appleScript = NSAppleScript(source: appleScriptSource) else {
                throw UpdateError.installFailed("Unable to prepare administrator installer.")
            }
            appleScript.executeAndReturnError(&errorInfo)
            if let errorInfo {
                let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "Administrator permission was denied."
                throw UpdateError.installFailed(message)
            }
        } else {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c",
                "nohup /bin/sh \"$1\" \"$2\" \"$3\" \"$4\" \"$5\" \"$6\" \"$7\" </dev/null >/dev/null 2>&1 &",
                "sh",
                scriptURL.path,
                "\(pid)",
                stagedApp.path,
                targetApp.path,
                workDir.path,
                cleanupFileURL.path,
                "\(userUID)",
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
    }

    @discardableResult
    nonisolated private static func runTool(_ path: String, args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw UpdateError.installFailed(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}

// MARK: - Download Helper

private final class UpdateDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?

    private init(destination: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    static func download(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let helper = UpdateDownloader(destination: destination, onProgress: onProgress)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                helper.continuation = cont
                let config = URLSessionConfiguration.ephemeral
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                let session = URLSession(configuration: config, delegate: helper, delegateQueue: nil)
                helper.session = session
                session.downloadTask(with: url).resume()
            }
        } onCancel: {
            helper.session?.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw UpdateError.httpStatus(http.statusCode)
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            onProgress(1.0)
            continuation?.resume()
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, let cont = continuation {
            cont.resume(throwing: error)
            continuation = nil
            session.finishTasksAndInvalidate()
        }
    }
}

// MARK: - Supporting Types

private struct GitHubReleasePayload: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlUrl: String
    let publishedAt: String?
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    struct Asset: Decodable {
        let name: String
        let size: Int64
        let browserDownloadUrl: String
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case browserDownloadUrl = "browser_download_url"
            case digest
        }
    }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlUrl = "html_url"
        case publishedAt = "published_at"
        case draft
        case prerelease
        case assets
    }
}

private enum UpdateError: LocalizedError {
    case invalidURL
    case badResponse
    case httpStatus(Int)
    case emptyDownload
    case checksumMismatch
    case unsupportedArchive
    case missingAppBundle
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid update URL."
        case .badResponse:
            return "Unexpected response from GitHub."
        case .httpStatus(let code):
            return "GitHub returned HTTP \(code)."
        case .emptyDownload:
            return "Downloaded update file was empty."
        case .checksumMismatch:
            return "Update verification failed (SHA-256 mismatch)."
        case .unsupportedArchive:
            return "Unsupported update package format."
        case .missingAppBundle:
            return "Could not find CloudGallery.app inside the update."
        case .installFailed(let message):
            return message.isEmpty ? "Could not install the update." : message
        }
    }
}
