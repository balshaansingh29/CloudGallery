import AppKit
import SwiftUI

struct MenuBarStatusLabel: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var backup = BackupManager.shared
    @State private var updater = AppUpdater.shared

    private var iconSymbol: String {
        if store.allProcessesPaused {
            return "pause.circle"
        }
        if backup.state == .backingUp {
            return "externaldrive.badge.timemachine"
        }
        if backup.offlineCacheState == .caching {
            return "icloud.and.arrow.down"
        }
        if store.isSyncing {
            return "arrow.triangle.2.circlepath"
        }
        if case .failed = backup.state {
            return "externaldrive.badge.exclamationmark"
        }
        if case .paused(let reason) = backup.state, reason != .driveDisconnected {
            switch reason {
            case .waitingForCharger: return "bolt.slash"
            case .waitingForNetwork: return "wifi.slash"
            case .waitingForUnmeteredNetwork: return "antenna.radiowaves.left.and.right.slash"
            case .user, .driveDisconnected: return "pause.circle"
            }
        }
        if let symbol = activeOtherProcessSymbol {
            return symbol
        }
        if case .downloading = updater.state {
            return "arrow.down.circle"
        }
        return "photo.on.rectangle"
    }

    private var activeOtherProcessSymbol: String? {
        if store.busyMessage != nil { return "arrow.up.doc" }
        if let face = store.faceScanProgress { return face.symbol }
        if let places = store.placesScanProgress { return places.symbol }
        if let video = store.onlineVideoScanProgress, !video.isFinished {
            if video.isPaused && video.pauseReason == .waitingForCharger {
                return "bolt.slash"
            }
            if video.isPaused && video.pauseReason == .pausedAll {
                return "pause.circle"
            }
            return "video"
        }
        if store.isOptimizingFaceData { return "sparkles" }
        if store.isScanningDuplicates { return "square.on.square" }
        return nil
    }

    var body: some View {
        Image(systemName: iconSymbol)
            .onReceive(NotificationCenter.default.publisher(for: .cloudGalleryOpenMainWindow)) { _ in
                NSApp.activate(ignoringOtherApps: true)
                if let mainWin = updater.mainWindow, mainWin.isVisible || mainWin.isMiniaturized {
                    if mainWin.isMiniaturized { mainWin.deminiaturize(nil) }
                    mainWin.makeKeyAndOrderFront(nil)
                } else {
                    openWindow(id: "main")
                    DispatchQueue.main.async {
                        NSApp.activate(ignoringOtherApps: true)
                        updater.mainWindow?.makeKeyAndOrderFront(nil)
                    }
                }
            }
    }
}

private struct MenuBarSpinner: View {
    var size: CGFloat = 11

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .scaleEffect(size / 16)
            .frame(width: size, height: size)
    }
}

struct MenuBarPopoverView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var backup = BackupManager.shared
    @State private var updater = AppUpdater.shared
    @State private var accent = SystemAccent.shared
    @State private var refreshTask: Task<Void, Never>?

    private var pendingBackupCount: Int {
        backup.diff.pendingActionCount(mirrorDeletions: backup.config.mirrorDeletions)
    }

    private var otherProcesses: [ActivityProgress] {
        var list = store.sidebarProcesses.filter {
            $0.id != "backup" && $0.id != "backupOfflineCache" && $0.id != "import"
        }
        switch updater.state {
        case .downloading(let release, let fraction):
            list.append(ActivityProgress(
                id: "update",
                label: "Update \(Int((fraction * 100).rounded()))%",
                detail: "Downloading \(release.assetName)…",
                symbol: "arrow.down.circle",
                fraction: fraction
            ))
        case .checking:
            list.append(ActivityProgress(
                id: "update",
                label: "Checking updates…",
                detail: "Checking GitHub Releases…",
                symbol: "arrow.down.circle",
                fraction: nil
            ))
        case .verifying:
            list.append(ActivityProgress(
                id: "update",
                label: "Verifying update…",
                detail: "Verifying update package…",
                symbol: "checkmark.shield",
                fraction: nil
            ))
        case .installing:
            list.append(ActivityProgress(
                id: "update",
                label: "Installing update…",
                detail: "Installing Cloud Gallery update…",
                symbol: "arrow.down.circle",
                fraction: nil
            ))
        default:
            break
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            Divider()

            if store.allProcessesPaused {
                pausedAllBanner
            }

            cloudSourcesCard

            driveBackupCard

            otherProcessesCard

            Divider()

            footerSection
        }
        .padding(12)
        .frame(width: 376)
        .onAppear {
            refreshTask?.cancel()
            refreshTask = Task {
                await backup.refreshDriveInfoAsync()
                backup.refreshOfflineCacheStats()
            }
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    // MARK: Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text("Cloud Gallery")
                    .font(.headline)
                Text("\(store.counts.total) items • \(store.accounts.count) \(store.accounts.count == 1 ? "source" : "sources")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer()

            HStack(spacing: 6) {
                pauseAllButton

                Button {
                    openMainWindow()
                } label: {
                    Label("Open", systemImage: "macwindow")
                        .labelStyle(.titleAndIcon)
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var pauseAllButton: some View {
        if store.allProcessesPaused {
            Button {
                store.resumeAllProcesses()
            } label: {
                Label("Resume All", systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
            .help("Resume syncing, scanning, backup, and caching")
        } else {
            Button {
                store.pauseAllProcesses()
            } label: {
                Label("Pause All", systemImage: "pause.fill")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Pause all syncing, scanning, backup, and caching processes")
        }
    }

    private var pausedAllBanner: some View {
        HStack(spacing: 7) {
            Image(systemName: "pause.circle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text("All background processes are paused.")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: Cloud Sources

    private var cloudSourcesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Cloud Sources", systemImage: "icloud")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if store.allProcessesPaused {
                    Label("Paused", systemImage: "pause.circle.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                } else if store.isSyncing {
                    HStack(spacing: 5) {
                        MenuBarSpinner(size: 11)
                        Text("Syncing…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if !store.accounts.isEmpty {
                    Button {
                        store.syncAll()
                    } label: {
                        Label("Sync All", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if store.accounts.isEmpty {
                HStack {
                    Text("No cloud folders or accounts added.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add…") {
                        openMainWindow {
                            store.showAddSource = true
                        }
                    }
                    .controlSize(.mini)
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(store.accounts.prefix(4)) { account in
                        HStack(spacing: 7) {
                            Image(systemName: account.kind.symbol)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 14)

                            Text(account.displayName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            sourceStatusBadge(for: account)
                        }
                    }
                    if store.accounts.count > 4 {
                        Text("+\(store.accounts.count - 4) more sources")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func sourceStatusBadge(for account: Account) -> some View {
        switch store.syncStates[account.id] ?? .idle {
        case .syncing(let n):
            HStack(spacing: 4) {
                Text(n > 0 ? "Importing \(n)" : "Syncing…")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                MenuBarSpinner(size: 10)
            }
        case .failed(let msg):
            Label("Failed", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
                .help(msg)
        case .done(let date):
            Text(date.formatted(date: .omitted, time: .shortened))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        case .idle:
            Text("Ready")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: Drive Backup & Offline Cache

    private var driveBackupCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Drive Backup", systemImage: "externaldrive.badge.timemachine")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if backup.hasDestination {
                    Text(backup.isDriveConnected ? "Connected" : "Disconnected")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .foregroundStyle(backup.isDriveConnected ? Color.green : Color.orange)
                        .background(
                            (backup.isDriveConnected ? Color.green : Color.orange).opacity(0.14),
                            in: Capsule()
                        )
                }
            }

            if backup.hasDestination {
                Text(driveBackupMenuStatusSummary(backup))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if backup.state == .scanning {
                    HStack(spacing: 6) {
                        MenuBarSpinner(size: 11)
                        Text("Scanning external drive for changes…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if let prog = backup.progress, (backup.state == .backingUp || backup.state.isPaused) {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: prog.fraction, total: 1)
                            .progressViewStyle(.linear)
                            .tint(backup.state.isPaused ? .orange : accent.color)
                        HStack {
                            Text(prog.currentItemName ?? (backup.state.isPaused ? "Paused" : "Copying…"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            let pct = Int((prog.fraction * 100).rounded())
                            Text("\(prog.completedItems)/\(max(1, prog.totalItems)) (\(pct)%)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if backup.backedUpItemCount > 0 || backup.diff.scannedAt != nil {
                    HStack(spacing: 4) {
                        Text("\(backup.backedUpItemCount) backed up")
                        if let last = backup.lastBackupDate {
                            Text("• Last \(last.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                if backup.config.offlineCacheLimitMB > 0 || backup.offlineCacheBytes > 0 {
                    Divider().opacity(0.5)
                    offlineCacheSubrow
                }

                HStack(spacing: 6) {
                    backupPrimaryButton

                    if !backup.isDriveConnected && backup.config.offlineCacheLimitMB > 0 {
                        offlineCacheActionButton
                    }

                    Spacer()

                    Button("Open Backup") {
                        openMainWindow {
                            store.openDriveBackup()
                        }
                    }
                    .controlSize(.mini)
                }
            } else {
                HStack {
                    Text("No external backup drive chosen.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Set Up…") {
                        openMainWindow {
                            store.openDriveBackup()
                        }
                    }
                    .controlSize(.mini)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private var offlineCacheSubrow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Offline Cache", systemImage: "icloud.and.arrow.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                let used = ByteCountFormatter.string(fromByteCount: backup.offlineCacheBytes, countStyle: .file)
                let limit = ByteCountFormatter.string(fromByteCount: backup.offlineCacheLimitBytes, countStyle: .file)
                Text(backup.offlineCacheLimitBytes > 0
                     ? "\(used) / \(limit) • \(backup.offlineCacheItemCount)"
                     : "\(used) • \(backup.offlineCacheItemCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if backup.offlineCacheState == .caching, let prog = backup.offlineCacheProgress {
                ProgressView(value: prog.fraction, total: 1)
                    .progressViewStyle(.linear)
                    .tint(accent.color)
                HStack {
                    Text(prog.currentItemName ?? "Pre-caching offline…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    let pct = Int((prog.fraction * 100).rounded())
                    Text("\(prog.completedItems)/\(max(1, prog.totalItems)) (\(pct)%)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if case .pausedWaitingForNetwork(let reason) = backup.offlineCacheState {
                Text(reason == .waitingForNetwork
                     ? "Paused — waiting for internet"
                     : "Paused on Low Data Mode / Hotspot")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else if case .failed(let msg) = backup.offlineCacheState {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

            if backup.offlineCacheSkippedOversizedCount > 0 {
                let n = backup.offlineCacheSkippedOversizedCount
                Text("\(n) pending \(n == 1 ? "file exceeds" : "files exceed") cache limit")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var backupPrimaryButton: some View {
        switch backup.state {
        case .backingUp:
            Button {
                backup.pauseBackup()
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)

        case .paused(let reason):
            Button {
                backup.startOrResumeBackup()
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .disabled(reason == .driveDisconnected && !backup.isDriveConnected)

        default:
            Button {
                backup.startOrResumeBackup()
            } label: {
                Label(pendingBackupCount > 0 ? "Back Up" : "Up to Date",
                      systemImage: pendingBackupCount > 0 ? "play.fill" : "checkmark")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .disabled(!backup.isDriveConnected || backup.state == .scanning || pendingBackupCount == 0 || backup.driveInfo?.isWritable == false)
        }
    }

    @ViewBuilder
    private var offlineCacheActionButton: some View {
        if backup.offlineCacheState == .caching {
            Button("Pause Cache") {
                backup.pauseOfflineCaching()
            }
            .controlSize(.mini)
        } else if backup.offlineCacheQueuedCount > 0 {
            Button(backup.offlineCacheState == .pausedByUser ? "Resume Cache" : "Cache Now") {
                backup.startOfflineCaching(userInitiated: true)
            }
            .controlSize(.mini)
        }
    }

    // MARK: Other Background Processes

    private var otherProcessesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Background Processes", systemImage: "gauge.with.dots.needle.33percent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !otherProcesses.isEmpty {
                    Text("\(otherProcesses.count) active")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if otherProcesses.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: store.allProcessesPaused ? "pause.circle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(store.allProcessesPaused ? .orange : .green)
                    Text(store.allProcessesPaused
                         ? "Paused • \(store.people.count) people • \(store.placeGroups.count) places"
                         : "All scans idle • \(store.people.count) people • \(store.placeGroups.count) places")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(otherProcesses) { process in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: process.symbol)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 14)

                                Text(process.label)
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                                    .lineLimit(1)

                                Spacer()

                                if let fraction = process.fraction {
                                    Text("\(Int((fraction * 100).rounded()))%")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    MenuBarSpinner(size: 10)
                                }
                            }

                            if let fraction = process.fraction {
                                ProgressView(value: min(max(fraction, 0), 1), total: 1)
                                    .progressViewStyle(.linear)
                                    .tint(accent.color)
                            }
                        }
                        .help(process.detail)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: Footer

    private var footerSection: some View {
        HStack(spacing: 8) {
            Button {
                openSettingsTab(.general)
            } label: {
                Label("Settings…", systemImage: "gearshape")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            if let release = updater.availableRelease {
                Button("Update \(release.tagName)") {
                    openMainWindow {
                        updater.showUpdateSheet = true
                    }
                }
                .font(.caption2.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Spacer()

            Button("Quit") {
                NSApp.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: Window Helpers

    private func openMainWindow(then action: (@MainActor () -> Void)? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWin = updater.mainWindow, mainWin.isVisible || mainWin.isMiniaturized {
            if mainWin.isMiniaturized { mainWin.deminiaturize(nil) }
            mainWin.makeKeyAndOrderFront(nil)
            mainWin.orderFrontRegardless()
            action?()
        } else {
            openWindow(id: "main")
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                updater.mainWindow?.makeKeyAndOrderFront(nil)
                updater.mainWindow?.orderFrontRegardless()
                action?()
            }
        }
    }

    private func openSettingsTab(_ tab: SettingsTab) {
        store.selectedSettingsTab = tab
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            updater.settingsWindow?.makeKeyAndOrderFront(nil)
            updater.settingsWindow?.orderFrontRegardless()
        }
    }
}
