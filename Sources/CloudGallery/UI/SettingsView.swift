import AppKit
import SwiftUI

/// The Settings window (⌘,): General, Appearance, Sources, Backup, Faces, Hidden and About.
struct SettingsView: View {
    @Environment(LibraryStore.self) private var store
    @State private var accent = SystemAccent.shared
    @State private var updater = AppUpdater.shared

    var body: some View {
        @Bindable var store = store
        TabView(selection: $store.selectedSettingsTab) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            AppearanceSettings()
                .tabItem { Label("Appearance", systemImage: "paintbrush") }
                .tag(SettingsTab.appearance)
            SourcesView(showsDone: false)
                .tabItem { Label("Sources", systemImage: "externaldrive.connected.to.line.below") }
                .tag(SettingsTab.sources)
            BackupSettingsForm()
                .tabItem { Label("Backup", systemImage: "externaldrive.badge.timemachine") }
                .tag(SettingsTab.backup)
            FacesSettings()
                .tabItem { Label("Faces", systemImage: "face.smiling") }
                .tag(SettingsTab.faces)
            HiddenSettings()
                .tabItem { Label("Hidden", systemImage: "eye.slash") }
                .tag(SettingsTab.hidden)
            AboutSettings()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(SettingsTab.about)
        }
        .tint(accent.color)
        .frame(width: 640, height: 600)
        .onAppear { accent.refresh() }
        .trackWindow { updater.settingsWindow = $0 }
        .sheet(isPresented: updater.modalBinding(for: .settings)) {
            UpdaterModalView(updater: updater)
                .tint(accent.color)
        }
        .updateConfirmationAlert(
            updater: updater,
            isActive: updater.activeSheet == nil && updater.sheetHost == .settings
        )
    }
}

private struct GeneralSettings: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("defaultGrouping") private var defaultGrouping = Grouping.month.rawValue
    @AppStorage("defaultThumbSize") private var defaultThumbSize = 160.0
    @AppStorage("autoSyncMinutes") private var autoSyncMinutes = 5
    @AppStorage("confirmBeforeTrash") private var confirmBeforeTrash = true
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    @AppStorage("keepRunningInMenuBar") private var keepRunningInMenuBar = false
    @AppStorage("hideDockIconInMenuBar") private var hideDockIconInMenuBar = false
    @State private var loginItem = LoginItemManager.shared

    var body: some View {
        Form {
            Section("Library") {
                Picker("Group photos by", selection: $defaultGrouping) {
                    Text("Month").tag(Grouping.month.rawValue)
                    Text("Day").tag(Grouping.day.rawValue)
                }
                .pickerStyle(.segmented)
                .onChange(of: defaultGrouping) {
                    withAnimation(.fluid) { store.grouping = Grouping(rawValue: defaultGrouping) ?? .month }
                }

                LabeledContent("Default thumbnail size") {
                    Slider(value: $defaultThumbSize, in: 90...320)
                        .frame(width: 180)
                        .onChange(of: defaultThumbSize) { store.thumbSize = defaultThumbSize }
                }

                Picker("Check sources for new photos", selection: $autoSyncMinutes) {
                    Text("Every 5 minutes").tag(5)
                    Text("Every 15 minutes").tag(15)
                    Text("Every 30 minutes").tag(30)
                    Text("Only when I sync").tag(0)
                }
            }

            Section("Startup") {
                Toggle(
                    "Launch at login",
                    isOn: Binding(
                        get: { loginItem.isEnabled },
                        set: { loginItem.setEnabled($0) }
                    )
                )
                if loginItem.requiresApproval {
                    HStack(spacing: 8) {
                        Text("Allow Cloud Gallery in System Settings → Login Items to finish setup.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Settings…") {
                            loginItem.openLoginItemsSettings()
                        }
                        .controlSize(.mini)
                    }
                } else if let error = loginItem.lastError {
                    HStack(spacing: 8) {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        if loginItem.isRunningAsAppBundle {
                            Button("Login Items…") {
                                loginItem.openLoginItemsSettings()
                            }
                            .controlSize(.mini)
                        }
                    }
                } else if !loginItem.isRunningAsAppBundle {
                    Text("Install CloudGallery.app into Applications to register as a macOS login item.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Automatically opens Cloud Gallery when you log in to your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Menu Bar") {
                Toggle("Show status icon in the macOS menu bar", isOn: $showMenuBarExtra)
                    .onChange(of: showMenuBarExtra) { _, _ in
                        AppActivationPolicy.syncFromDefaults(keepFocusOnWindow: AppUpdater.shared.settingsWindow)
                    }
                Toggle("Keep running in menu bar when the main window closes", isOn: $keepRunningInMenuBar)
                    .disabled(!showMenuBarExtra || hideDockIconInMenuBar)
                Toggle("Hide Dock icon when in menu bar", isOn: $hideDockIconInMenuBar)
                    .disabled(!showMenuBarExtra)
                    .onChange(of: hideDockIconInMenuBar) { _, newValue in
                        if newValue && !keepRunningInMenuBar {
                            keepRunningInMenuBar = true
                        }
                        AppActivationPolicy.syncFromDefaults(keepFocusOnWindow: AppUpdater.shared.settingsWindow)
                    }
                Text("Shows live cloud sync, Drive Backup, offline pre-cache, and background scan status from the menu bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Deleting") {
                Toggle("Ask before moving items to the Trash", isOn: $confirmBeforeTrash)
                Text("Deleted items always go to the macOS Trash, so they can be put back.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Reset") {
                Button("Restore Default Settings") { restore() }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loginItem.refresh()
        }
    }

    private func restore() {
        let keys = ["defaultGrouping", "defaultThumbSize", "autoSyncMinutes", "confirmBeforeTrash",
                    "showMenuBarExtra", "keepRunningInMenuBar", "hideDockIconInMenuBar",
                    "gridSpacing", "gridCornerRadius", "reduceAnimations", "glassIntensity", "glassTint"]
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        defaultGrouping = Grouping.month.rawValue
        defaultThumbSize = 160
        autoSyncMinutes = 5
        confirmBeforeTrash = true
        showMenuBarExtra = true
        keepRunningInMenuBar = false
        hideDockIconInMenuBar = false
        AppActivationPolicy.syncFromDefaults(keepFocusOnWindow: AppUpdater.shared.settingsWindow)
        if loginItem.isEnabled {
            loginItem.setEnabled(false)
        }
    }
}

private struct AppearanceSettings: View {
    @AppStorage("gridSpacing") private var spacing = 2.0
    @AppStorage("gridCornerRadius") private var radius = 0.0
    @AppStorage("reduceAnimations") private var reduceAnimations = false
    @AppStorage("glassIntensity") private var glassIntensity = 0.5
    @AppStorage("glassTint") private var glassTint = true
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @State private var accent = SystemAccent.shared

    var body: some View {
        Form {
            Section("Grid") {
                preview
                LabeledContent("Spacing") {
                    Slider(value: $spacing, in: 0...12, step: 1).frame(width: 180)
                }
                LabeledContent("Rounded corners") {
                    Slider(value: $radius, in: 0...16, step: 1).frame(width: 180)
                }
            }

            Section("Accent color") {
                LabeledContent {
                    HStack(spacing: 8) {
                        Button {
                            accent.refresh(force: true)
                        } label: {
                            Label("Update", systemImage: "arrow.clockwise")
                        }
                        .help("Refresh accent color from macOS System Settings")

                        Button("Open System Settings…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Appearance-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if accent.isMulticolor {
                            Circle()
                                .fill(
                                    AngularGradient(
                                        colors: [.red, .orange, .yellow, .green, .blue, .purple, .pink, .red],
                                        center: .center
                                    )
                                )
                                .frame(width: 14, height: 14)
                        } else {
                            Circle().fill(accent.color).frame(width: 14, height: 14)
                        }
                        Text("Matches your Mac (\(accent.label))")
                    }
                }
                Text("Selection, buttons, loaders and glass tint follow the accent color chosen in System Settings → Appearance. Click Update to re-sync immediately.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Liquid Glass") {
                glassPreview
                LabeledContent("Intensity") {
                    HStack {
                        Text("Clear").font(.caption).foregroundStyle(.secondary)
                        Slider(value: $glassIntensity, in: 0...1).frame(width: 160)
                        Text("Frosted").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle("Tint glass with the accent color", isOn: $glassTint)
                Text("Applies to the toolbar capsules, selection bar, viewer controls, filmstrip and info panel. Full Liquid Glass needs macOS 26; earlier versions use matching materials.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Motion") {
                Toggle("Reduce animations", isOn: $reduceAnimations)
                Text(systemReduceMotion
                     ? "Reduce Motion is also on in macOS, so animations are already simplified."
                     : "Replaces sliding and springs with quick fades. Also follows the macOS Reduce Motion setting.")
                    .font(.caption).foregroundStyle(.secondary)
                if systemReduceTransparency {
                    Text("Reduce Transparency is on in macOS: glass surfaces are shown solid.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .animation(.fluid, value: spacing)
        .animation(.fluid, value: radius)
    }

    /// Glass over a colorful backdrop so changes to the slider are easy to see.
    private var glassPreview: some View {
        ZStack {
            LinearGradient(colors: [.pink, .orange, .yellow, .green, .cyan, .purple],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            HStack(spacing: 14) {
                Image(systemName: "heart.fill")
                Image(systemName: "square.and.arrow.up")
                Image(systemName: "trash")
            }
            .font(.title3)
            .padding(.horizontal, 22).frame(height: 46)
            .glassSurface(in: Capsule(), interactive: true)
        }
        .frame(height: 90)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Live preview of the two grid settings.
    private var preview: some View {
        let colors: [Color] = [0.58, 0.08, 0.35, 0.92, 0.5, 0.13, 0.75, 0.02].map { Color(hue: $0, saturation: 0.55, brightness: 0.9) }
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: 4), spacing: spacing) {
            ForEach(Array(colors.enumerated()), id: \.offset) { _, c in
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(LinearGradient(colors: [c, c.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .aspectRatio(1, contentMode: .fit)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct AboutSettings: View {
    @Environment(LibraryStore.self) private var store
    @State private var updater = AppUpdater.shared

    var body: some View {
        @Bindable var updater = updater

        Form {
            Section {
                VStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().frame(width: 84, height: 84)
                        .appearRise()
                    Text("Cloud Gallery")
                        .font(.title2.weight(.semibold))
                        .appearRise(delay: 0.04)
                    Text("Version \(updater.currentVersion)")
                        .foregroundStyle(.secondary)
                        .appearRise(delay: 0.08)
                    Text("Browse photos and videos from your cloud folders in one place. Originals stay where they are and are streamed only when you view them.")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 400)
                        .appearRise(delay: 0.12)
                    HStack(spacing: 10) {
                        Button {
                            updater.presentChangelog(from: .settings)
                        } label: {
                            Label("Changelog…", systemImage: "list.bullet.rectangle.portrait")
                        }
                        .controlSize(.small)

                        Button {
                            store.showOnboarding = true
                            if let mainWin = updater.mainWindow {
                                mainWin.makeKeyAndOrderFront(nil)
                            }
                        } label: {
                            Label("Welcome Tour…", systemImage: "sparkles")
                        }
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            Section("Software Updates") {
                LabeledContent("Status") {
                    HStack(spacing: 10) {
                        statusText
                        if let release = updater.availableRelease, !updater.state.isBusy {
                            Button("Check…") {
                                Task { await updater.checkForUpdates(userInitiated: true, from: .settings) }
                            }
                            Button("Install \(release.tagName)") {
                                updater.requestInstall(release, from: .settings)
                            }
                            .prominentGlassButton()
                        } else {
                            Button("Check for Updates…") {
                                Task { await updater.checkForUpdates(userInitiated: true, from: .settings) }
                            }
                            .disabled(updater.state.isBusy)
                        }
                    }
                }

                Toggle("Check for updates automatically", isOn: $updater.autoCheckEnabled)
                Toggle("Ask before updating", isOn: $updater.askBeforeUpdating)
                Toggle("Automatically download and install updates", isOn: $updater.autoInstallEnabled)
                    .disabled(updater.askBeforeUpdating)
                Text(updater.askBeforeUpdating
                     ? "Cloud Gallery will ask for confirmation before downloading and installing an update. Turn off “Ask before updating” for hands-free installs."
                     : "Updates are downloaded directly from GitHub Releases, verified, installed in place, and relaunched automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Links") {
                LabeledContent("GitHub Repository") {
                    Link("balshaansingh29/CloudGallery",
                         destination: URL(string: "https://github.com/\(AppUpdater.repoSlug)")!)
                }
                LabeledContent("Homebrew") {
                    Text("brew install --cask --no-quarantine balshaansingh29/tap/cloud-gallery")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var statusText: some View {
        switch updater.state {
        case .checking:
            HStack(spacing: 6) {
                MinimalLoader(size: 13, lineWidth: 1.5)
                Text("Checking…").font(.caption).foregroundStyle(.secondary)
            }
        case .available(let release):
            Text("\(release.tagName) available")
                .font(.caption.weight(.medium))
                .foregroundStyle(.tint)
        case .downloading(_, let progress):
            Text("Downloading \(Int((progress * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        case .verifying:
            Text("Verifying…").font(.caption).foregroundStyle(.secondary)
        case .installing:
            Text("Installing…").font(.caption).foregroundStyle(.secondary)
        case .upToDate(let date):
            Text("Up to date • \(date.formatted(date: .omitted, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .error:
            Text("Check failed").font(.caption).foregroundStyle(.orange)
        case .idle:
            if let last = updater.lastCheckedDate {
                Text("Checked \(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct HiddenSettings: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        Form {
            Section {
                if store.hiddenPeople.isEmpty {
                    Text("No hidden people. Right-click a person in the sidebar or click Hide in Calibration to hide them from People.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.hiddenPeople) { person in
                        HStack(spacing: 12) {
                            PersonAvatar(person: person, size: 34)
                                .overlay(Circle().stroke(Color.primary.opacity(0.12), lineWidth: 1))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.displayName(person))
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text("\(person.itemIDs.count) \(person.itemIDs.count == 1 ? "photo" : "photos")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Show Again") {
                                Task { await store.unhidePerson(person.id) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } header: {
                HStack {
                    Text(store.hiddenPeople.isEmpty ? "Hidden People" : "Hidden People (\(store.hiddenPeople.count))")
                    Spacer()
                    if !store.hiddenPeople.isEmpty {
                        Button("Show All") {
                            Task { await store.unhideAllPeople() }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }

            Section {
                if store.ignoredFolders.isEmpty {
                    Text("No ignored folders. Right-click any photo and choose Ignore Folder to hide photos from that folder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.ignoredFolders) { folder in
                        let accountName = store.accounts.first { $0.id == folder.accountID }?.displayName ?? "Source"
                        let itemCount = store.hiddenItemCount(in: folder)
                        HStack(spacing: 12) {
                            Image(systemName: "folder.badge.minus")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                                .frame(width: 34, height: 34)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder.displayName)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text("\(accountName) • \(folder.path.isEmpty ? "Top level" : folder.path) • \(itemCount) \(itemCount == 1 ? "item" : "items")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button("Show Again") {
                                store.unignoreFolder(folder)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } header: {
                HStack {
                    Text(store.ignoredFolders.isEmpty ? "Ignored Folders" : "Ignored Folders (\(store.ignoredFolders.count))")
                    Spacer()
                    if !store.ignoredFolders.isEmpty {
                        Button("Show All") {
                            store.unignoreAllFolders()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct FacesSettings: View {
    @Environment(LibraryStore.self) private var store
    @State private var accent = SystemAccent.shared
    @State private var faceDataSize: Int64 = 0

    @AppStorage("scanFaces") private var scanFaces = true
    @AppStorage("autoRefreshReferenceAnchors") private var autoRefreshReferenceAnchors = true
    @AppStorage("scanOnlineVideosSlowly") private var scanOnlineVideosSlowly = false
    @AppStorage("scanOnlineVideosOnlyOnCharging") private var scanOnlineVideosOnlyOnCharging = false

    private var totalPeopleCount: Int {
        store.people.count + store.hiddenPeople.count
    }

    var body: some View {
        Form {
            Section("Recognition") {
                Toggle("Group photos and videos by the people in them", isOn: $scanFaces)
                Toggle("Auto-update reference anchors with diverse new looks", isOn: $autoRefreshReferenceAnchors)
                    .disabled(!scanFaces)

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

                Text("Faces are aligned and matched on this Mac using small previews and per-person calibration; nothing is uploaded. When auto-update is on, crisp distinct poses can refresh each person's dynamic reference anchors over time unless locked in Calibrate. Online video scanning is off by default, samples frames gently without saving full videos to disk, and can be restricted to charging power. Place names use Apple's geocoder with approximate coordinates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Face Data & Optimisation") {
                LabeledContent("People indexed") {
                    Text("\(totalPeopleCount) \(totalPeopleCount == 1 ? "person" : "people") (\(store.hiddenPeople.count) hidden)")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Face database") {
                    HStack(spacing: 10) {
                        Text(ByteCountFormatter.string(fromByteCount: faceDataSize, countStyle: .file))
                            .foregroundStyle(.secondary)
                        Button {
                            optimizeFaces()
                        } label: {
                            if store.isOptimizingFaceData {
                                HStack(spacing: 6) {
                                    MinimalLoader(size: 12, lineWidth: 1.5)
                                    Text("Optimising…")
                                }
                            } else {
                                Text("Optimise Face Data")
                            }
                        }
                        .disabled(store.isOptimizingFaceData || (faceDataSize == 0 && totalPeopleCount == 0))
                    }
                }

                if store.isOptimizingFaceData {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: min(max(store.faceOptimizationProgress, 0), 1), total: 1)
                            .progressViewStyle(.linear)
                            .tint(accent.color)
                        HStack {
                            Text(store.faceOptimizationStage ?? "Optimising face data…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int((store.faceOptimizationProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                } else if let summary = store.lastFaceOptimizationSummary {
                    Label(optimizationStatusText(summary), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("Optimising removes stale records from deleted items, merges duplicate video-frame detections, compacts legacy fields, prunes broken calibration references, and refines unlocked reference anchors up to each person's dynamic capacity.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Maintenance") {
                HStack {
                    Button("Re-scan Faces (Keep Names)") {
                        Task {
                            await store.rescanFacesPreservingNames()
                            refreshFaceDataSize()
                        }
                    }
                    .disabled(store.isOptimizingFaceData)
                    Spacer()
                    Button("Reset People & Places", role: .destructive) {
                        Task {
                            await store.resetPeopleAndPlaces()
                            refreshFaceDataSize()
                        }
                    }
                    .disabled(store.isOptimizingFaceData)
                }
            }
        }
        .formStyle(.grouped)
        .animation(.easeOut(duration: 0.2), value: store.isOptimizingFaceData)
        .animation(.easeOut(duration: 0.15), value: store.faceOptimizationProgress)
        .onChange(of: scanFaces) { store.restartInsights() }
        .onChange(of: scanOnlineVideosSlowly) { store.restartInsights() }
        .onChange(of: scanOnlineVideosOnlyOnCharging) { store.handleOnlineVideoChargingStateChanged() }
        .onAppear {
            refreshFaceDataSize()
            Task { await store.refreshOnlineVideoScanProgress() }
        }
    }

    @MainActor
    private func refreshFaceDataSize() {
        Task {
            faceDataSize = await store.faceDataSizeBytes()
        }
    }

    @MainActor
    private func optimizeFaces() {
        Task {
            _ = await store.optimizeFaceData()
            refreshFaceDataSize()
        }
    }

    private func optimizationStatusText(_ summary: FaceDataOptimizationSummary) -> String {
        var parts: [String] = []
        if summary.removedStaleFaces > 0 {
            parts.append("removed \(summary.removedStaleFaces) stale")
        }
        if summary.deduplicatedFaces > 0 {
            parts.append("merged \(summary.deduplicatedFaces) duplicate")
        }
        if summary.compactedLegacyFields > 0 {
            parts.append("compacted \(summary.compactedLegacyFields) legacy")
        }
        if summary.prunedCalibrationRefs > 0 {
            parts.append("pruned \(summary.prunedCalibrationRefs) broken refs")
        }
        if summary.anchorsRefinedPeople > 0 {
            let suffix = summary.anchorsRefinedPeople == 1 ? "person" : "people"
            parts.append("refined anchors for \(summary.anchorsRefinedPeople) \(suffix)")
        }
        if summary.savedBytes > 0 {
            let freed = ByteCountFormatter.string(fromByteCount: summary.savedBytes, countStyle: .file)
            parts.append("freed \(freed)")
        }
        if parts.isEmpty {
            let faceLabel = summary.afterFaces == 1 ? "face" : "faces"
            let peopleLabel = totalPeopleCount == 1 ? "person" : "people"
            return "Face data is already optimised (\(summary.afterFaces) \(faceLabel) across \(totalPeopleCount) \(peopleLabel))."
        }
        return "Optimised: " + parts.joined(separator: ", ") + "."
    }
}

