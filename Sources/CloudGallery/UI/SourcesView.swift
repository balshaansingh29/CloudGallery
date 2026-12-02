import SwiftUI

struct SourcesView: View {
    let showsDone: Bool

    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var detected: [DetectedFolder] = []
    @State private var connecting: ProviderKind?
    @State private var errorMessage: String?
    @State private var cacheSize: Int64 = 0
    @State private var showIDs = false

    // Same keys AppConfig reads. Only shown when AppConfig.enableAPISignIn is on.
    @AppStorage("ONEDRIVE_CLIENT_ID") private var oneDriveID = ""
    @AppStorage("GOOGLE_CLIENT_ID") private var googleID = ""
    @AppStorage("DROPBOX_APP_KEY") private var dropboxKey = ""
    @AppStorage("cacheThumbnailsOnDisk") private var cacheThumbs = true
    @AppStorage("scanFaces") private var scanFaces = true
    @AppStorage("scanOnlineVideosSlowly") private var scanOnlineVideosSlowly = false
    @AppStorage("scanOnlineVideosOnlyOnCharging") private var scanOnlineVideosOnlyOnCharging = false
    @AppStorage("thumbnailCacheLimitMB") private var cacheLimitMB = 300
    @State private var trimTask: Task<Void, Never>?

    private var available: [DetectedFolder] {
        detected.filter { f in !store.accounts.contains { $0.rootPath == f.id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sources").font(.title2.weight(.semibold))
            Text("Cloud Gallery reads the photos and videos in your cloud accounts. It never uploads, edits or deletes anything.")
                .font(.callout)
                .foregroundStyle(.secondary)

            List {
                Section("Add from this Mac") {
                    if available.isEmpty {
                        Text(detected.isEmpty
                             ? "No synced cloud folders found. Install and sign in to the OneDrive, Google Drive or Dropbox app, then reopen this window."
                             : "All detected cloud folders are already added.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(available) { folder in
                        HStack(spacing: 12) {
                            Image(systemName: folder.symbol)
                                .frame(width: 26)
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder.name)
                                Text("Uses your signed-in sync app")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Add") { store.addDetectedFolder(folder) }
                                .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 2)
                    }
                    HStack {
                        if available.count > 1 {
                            Button("Add All") { available.forEach { store.addDetectedFolder($0) } }
                        }
                        Spacer()
                        Button("Choose Another Folder…") { connect(.local) }
                            .disabled(connecting != nil)
                    }
                }

                if AppConfig.enableAPISignIn {
                    Section("Sign in directly") {
                        ForEach(ProviderKind.allCases.filter { $0 != .local }) { kind in
                            HStack(spacing: 12) {
                                Image(systemName: kind.symbol).frame(width: 26).foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(kind.title)
                                    if !kind.isConfigured {
                                        Text("Needs a client ID").font(.caption).foregroundStyle(.orange)
                                    }
                                }
                                Spacer()
                                if connecting == kind {
                                    MinimalLoader(size: 14, lineWidth: 1.6)
                                } else {
                                    Button("Connect") { connect(kind) }
                                        .disabled(!kind.isConfigured || connecting != nil)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        DisclosureGroup("Client IDs", isExpanded: $showIDs) {
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("OneDrive — Application (client) ID", text: $oneDriveID)
                                TextField("Google Drive — iOS client ID", text: $googleID)
                                TextField("Dropbox — App key", text: $dropboxKey)
                            }
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .padding(.top, 6)
                        }
                    }
                }

                if !store.accounts.isEmpty {
                    Section("Added") {
                        ForEach(store.accounts) { account in
                            HStack(spacing: 12) {
                                Image(systemName: account.kind.symbol).frame(width: 26)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(account.displayName)
                                    Text(account.detail ?? account.kind.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    Task { await store.removeSource(account) }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("People") {
                    Toggle("Group photos and videos by the people in them", isOn: $scanFaces)
                    HStack(spacing: 12) {
                        Toggle("Slowly scan online videos in the cloud for faces", isOn: $scanOnlineVideosSlowly)
                            .disabled(!scanFaces)
                        Spacer(minLength: 8)
                        if scanFaces && scanOnlineVideosSlowly, let progress = store.onlineVideoScanProgress {
                            OnlineVideoScanLoadingBar(progress: progress)
                        }
                    }
                    Toggle("Only scan online videos while charging", isOn: $scanOnlineVideosOnlyOnCharging)
                        .disabled(!scanFaces)
                        .padding(.leading, 20)
                    Text("Faces are aligned and matched on this Mac using small previews and per-person calibration; nothing is uploaded. Online video scanning is off by default, gently samples a few frames over time without saving full videos to disk, and can be limited to charging power. Place names use Apple's geocoder, which receives approximate coordinates.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Re-scan Faces (Keep Names)") {
                            Task { await store.rescanFacesPreservingNames() }
                        }
                        Spacer()
                        Button("Reset People & Places", role: .destructive) {
                            Task {
                                await InsightsEngine.shared.reset()
                                await store.refreshOnlineVideoScanProgress()
                            }
                        }
                    }
                }

                Section("Storage") {
                    Toggle("Keep thumbnails on disk", isOn: $cacheThumbs)
                    if cacheThumbs {
                        HStack {
                            Text("Thumbnail cache limit")
                            Spacer()
                            TextField("MB", value: $cacheLimitMB, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 80)
                            Text("MB").foregroundStyle(.secondary)
                            Stepper("", value: $cacheLimitMB, in: 0...100_000, step: 100)
                                .labelsHidden()
                        }
                        Text(cacheLimitMB == 0
                             ? "No limit: thumbnails are kept until you clear them."
                             : "When the cache grows past this size, the oldest thumbnails are removed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("Removing a source only removes it from Cloud Gallery; your files stay where they are. Files are opened through your sync app, which decides whether to keep a copy on this Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text("Thumbnail cache")
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file))
                            .foregroundStyle(.secondary)
                        Button("Clear") {
                            Task {
                                await CacheManager.clear()
                                refreshCacheSize()
                            }
                        }
                    }
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }

            if showsDone {
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .onChange(of: cacheLimitMB) { scheduleTrim() }
        .onChange(of: scanFaces) { store.restartInsights() }
        .onChange(of: scanOnlineVideosSlowly) { store.restartInsights() }
        .onChange(of: scanOnlineVideosOnlyOnCharging) { store.handleOnlineVideoChargingStateChanged() }
        .onAppear {
            refreshCacheSize()
            detected = LocalFolderProvider.detectSyncedFolders()
            showIDs = ProviderKind.allCases.contains { !$0.isConfigured }
            Task { await store.refreshOnlineVideoScanProgress() }
        }
    }

    /// Applies a new limit shortly after the user stops editing, so typing "500" doesn't trim at "5".
    @MainActor
    private func scheduleTrim() {
        if cacheLimitMB < 0 { cacheLimitMB = 0 }
        trimTask?.cancel()
        trimTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await Task.detached { await CacheManager.trimThumbnails() }.value
            refreshCacheSize()
        }
    }

    @MainActor
    private func connect(_ kind: ProviderKind) {
        errorMessage = nil
        connecting = kind
        Task {
            do {
                try await store.addSource(kind)
            } catch GalleryError.cancelled {
                // user closed the picker / sign-in window; nothing to report
            } catch {
                errorMessage = error.localizedDescription
            }
            connecting = nil
        }
    }

    @MainActor
    private func refreshCacheSize() {
        Task {
            cacheSize = await Task.detached { CacheManager.sizeOnDisk() }.value
        }
    }
}

private struct OnlineVideoScanLoadingBar: View {
    let progress: OnlineVideoScanProgress
    @State private var accent = SystemAccent.shared

    var body: some View {
        HStack(spacing: 7) {
            Capsule()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 86, height: 5)
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        let raw = progress.fraction
                        let fillFraction = progress.completed > 0 ? max(raw, 0.05) : 0.0
                        let barColor: Color = (progress.isFinished && progress.completed >= progress.total)
                            ? .green
                            : accent.color
                        Capsule()
                            .fill(barColor)
                            .frame(width: geo.size.width * fillFraction)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: progress.completed)

            if progress.isPaused {
                HStack(spacing: 4) {
                    if progress.pauseReason == .waitingForCharger {
                        Image(systemName: "bolt.slash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text("Paused \(progress.completed)/\(progress.total)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .help(progress.pauseReason == .waitingForCharger
                      ? "Paused until this Mac is charging"
                      : "Paused while playing video")
            } else {
                Text("\(progress.completed)/\(progress.total)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Online video face scan progress: \(progress.completed) of \(progress.total)")
    }
}
