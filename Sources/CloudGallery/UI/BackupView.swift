import AppKit
import SwiftUI

/// Dedicated Drive Backup destination shown when "Drive Backup" is selected in the sidebar.
struct BackupView: View {
    @Environment(LibraryStore.self) private var store
    @State private var backup = BackupManager.shared

    var body: some View {
        BackupSettingsForm()
            .softTopScrollEdge()
            .navigationTitle(store.title)
            .navigationSubtitle(backup.statusLabel)
    }
}

/// Shared grouped form used by both `BackupView` and the Backup tab in Settings.
struct BackupSettingsForm: View {
    @State private var backup = BackupManager.shared
    @State private var accent = SystemAccent.shared
    @State private var showResetAlert = false
    @State private var showErrors = false
    @State private var showVerifyDetails = false
    @State private var showActivityLog = false

    private var drive: BackupDriveInfo? { backup.driveInfo }
    private var diff: BackupDiffSummary { backup.diff }

    private var pendingCount: Int {
        diff.pendingActionCount(mirrorDeletions: backup.config.mirrorDeletions)
    }

    private var lowSpaceWarning: Bool {
        guard let avail = drive?.availableBytes, diff.bytesToTransfer > 0 else { return false }
        return diff.bytesToTransfer > avail
    }

    var body: some View {
        Form {
            destinationSection
            if backup.hasDestination {
                statusAndChangesSection
            }
            optionsSection
            offlineCacheSection
            if backup.hasDestination {
                maintenanceSection
            }
        }
        .formStyle(.grouped)
        .animation(.easeOut(duration: 0.2), value: backup.state)
        .animation(.easeOut(duration: 0.2), value: backup.offlineCacheState)
        .onAppear {
            Task {
                await backup.refreshDriveInfoAsync()
                if backup.hasDestination && !backup.state.isBusy {
                    backup.scanForChanges(force: false)
                }
            }
        }
        .alert("Reset Backup History?", isPresented: $showResetAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Reset History", role: .destructive) {
                backup.resetBackupManifest()
            }
        } message: {
            Text("This clears the backup tracking index so Cloud Gallery re-checks all files from scratch. Existing files on the external drive are not deleted.")
        }
        .sheet(isPresented: $showActivityLog) {
            BackupActivityLogSheet()
        }
    }

    @ViewBuilder
    private var destinationSection: some View {
        Section("External Drive") {
            if let drive {
                HStack(spacing: 12) {
                    Image(systemName: drive.isConnected
                          ? (drive.isExternal ? "externaldrive.fill" : "folder.fill")
                          : "externaldrive.badge.exclamationmark")
                        .font(.title2)
                        .foregroundStyle(drive.isConnected ? AnyShapeStyle(.tint) : AnyShapeStyle(.orange))
                        .frame(width: 36, height: 36)
                        .background(
                            Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(drive.displayName)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)

                            Text(drive.isConnected ? "Connected" : "Disconnected")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .foregroundStyle(drive.isConnected ? Color.green : Color.orange)
                                .background(
                                    (drive.isConnected ? Color.green : Color.orange).opacity(0.14),
                                    in: Capsule()
                                )
                        }

                        Text(drive.backupRootPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if drive.isConnected, let avail = drive.availableBytes {
                            let availStr = ByteCountFormatter.string(fromByteCount: avail, countStyle: .file)
                            if let total = drive.totalBytes {
                                let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                                Text("\(availStr) free of \(totalStr)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            } else {
                                Text("\(availStr) free")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                        }
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 6) {
                        Button("Change…") {
                            backup.chooseDestination()
                        }
                        .controlSize(.small)

                        Button("Reveal") {
                            backup.revealInFinder()
                        }
                        .controlSize(.small)
                        .disabled(!drive.isConnected)
                    }
                }

                if drive.isConnected && !drive.isWritable {
                    Label("This drive appears read-only. Choose a writable drive or partition to back up.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 10) {
                    primaryActionButton

                    Button {
                        backup.scanForChanges(force: true)
                    } label: {
                        Label("Scan for Changes", systemImage: "arrow.clockwise")
                    }
                    .disabled(backup.state == .backingUp || backup.state == .scanning || !drive.isConnected)

                    Spacer()

                    Text(backup.statusLabel)
                        .font(.caption)
                        .foregroundStyle(statusLabelColor)
                }

                if backup.state == .scanning {
                    HStack(spacing: 8) {
                        MinimalLoader(size: 13, lineWidth: 1.5)
                        Text("Scanning library and external drive for changes…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let prog = backup.progress, (backup.state == .backingUp || backup.state.isPaused) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: prog.fraction, total: 1)
                            .progressViewStyle(.linear)
                            .tint(backup.state.isPaused ? .orange : accent.color)

                        HStack(spacing: 8) {
                            Text(progressLeftCaption(prog))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(progressRightCaption(prog))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                if case .failed(let msg) = backup.state {
                    Label(msg, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let summary = backup.lastRunSummary, !backup.state.isBusy {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: summary.failedCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(summary.failedCount > 0 ? .orange : .green)
                            Text(runSummaryText(summary))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if !summary.errors.isEmpty {
                                Button(showErrors ? "Hide Details" : "Details") {
                                    showErrors.toggle()
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                        if showErrors && !summary.errors.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(summary.errors, id: \.self) { err in
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.plus")
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .frame(width: 36, height: 36)
                        .background(
                            Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    VStack(alignment: .leading, spacing: 3) {
                        Text("No Backup Drive Selected")
                            .font(.callout.weight(.semibold))
                        Text("Pick an external SSD or hard drive. Only new or modified photos and videos are copied on each run, and you can pause or resume anytime.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Choose Drive…") {
                        backup.chooseDestination()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        switch backup.state {
        case .backingUp:
            Button {
                backup.pauseBackup()
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .buttonStyle(.borderedProminent)

        case .paused(let reason):
            Button {
                backup.startOrResumeBackup()
            } label: {
                Label("Resume Backup", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(reason == .driveDisconnected && !backup.isDriveConnected)

        default:
            Button {
                backup.startOrResumeBackup()
            } label: {
                Label(pendingCount > 0 ? "Back Up Changes" : "Up to Date",
                      systemImage: pendingCount > 0 ? "externaldrive.badge.timemachine" : "checkmark")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!backup.isDriveConnected || backup.state == .scanning || pendingCount == 0 || drive?.isWritable == false)
        }
    }

    @ViewBuilder
    private var statusAndChangesSection: some View {
        Section("Incremental Changes") {
            LabeledContent("Backed up items") {
                HStack(spacing: 8) {
                    Text("\(backup.backedUpItemCount) items")
                        .monospacedDigit()
                    if let last = backup.lastBackupDate {
                        Text("• Last \(last.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            LabeledContent("Up to date on drive") {
                let bytes = ByteCountFormatter.string(fromByteCount: diff.upToDateBytes, countStyle: .file)
                Text("\(diff.upToDateCount) of \(diff.totalLibraryItems) (\(bytes))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if pendingCount > 0 {
                LabeledContent("Pending changes") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(pendingBreakdownText)
                            .font(.callout)
                            .monospacedDigit()
                        if diff.bytesToTransfer > 0 {
                            let sizeStr = ByteCountFormatter.string(fromByteCount: diff.bytesToTransfer, countStyle: .file)
                            Text("\(sizeStr) to copy")
                                .font(.caption)
                                .foregroundStyle(lowSpaceWarning ? .orange : .secondary)
                                .monospacedDigit()
                        }
                    }
                }
            } else if diff.scannedAt != nil {
                LabeledContent("Pending changes") {
                    Text(diff.removedFromLibraryCount > 0 && !backup.config.mirrorDeletions
                         ? "None (\(diff.removedFromLibraryCount) removed from library kept on drive)"
                         : "None — drive matches your library")
                        .foregroundStyle(.secondary)
                }
            }

            if lowSpaceWarning {
                Label("Not enough free space on \(drive?.displayName ?? "the drive") for all pending changes.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private var optionsSection: some View {
        Section("Options") {
            Toggle(
                "Automatically back up new changes when drive is connected",
                isOn: Binding(
                    get: { backup.config.autoBackupOnChanges },
                    set: { backup.setAutoBackupOnChanges($0) }
                )
            )
            Toggle(
                "Automatically resume when drive reconnects",
                isOn: Binding(
                    get: { backup.config.autoResumeWhenConnected },
                    set: { backup.setAutoResumeWhenConnected($0) }
                )
            )
            Toggle(
                "Only back up while Mac is charging",
                isOn: Binding(
                    get: { backup.config.onlyWhileCharging },
                    set: { backup.setOnlyWhileCharging($0) }
                )
            )
            Toggle(
                "Pause remote transfers on Low Data Mode or Hotspot",
                isOn: Binding(
                    get: { backup.config.pauseOnLowDataOrHotspot },
                    set: { backup.setPauseOnLowDataOrHotspot($0) }
                )
            )
            Toggle(
                "Verify SHA-256 checksum after copying to drive",
                isOn: Binding(
                    get: { backup.config.verifyBackupChecksums },
                    set: { backup.setVerifyBackupChecksums($0) }
                )
            )
            Toggle(
                "Remove files from drive when deleted from library",
                isOn: Binding(
                    get: { backup.config.mirrorDeletions },
                    set: { backup.setMirrorDeletions($0) }
                )
            )
            Text("Cloud Gallery scans for changes automatically whenever your sources sync or when you reconnect the drive. Keeping “Remove files from drive” off preserves an archival copy on your drive even if you delete photos from a cloud folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static let offlineCachePresetsMB: [(label: String, mb: Int)] = [
        ("Off", 0),
        ("500 MB", 500),
        ("1 GB", 1_000),
        ("2 GB", 2_000),
        ("5 GB", 5_000),
        ("10 GB", 10_000),
        ("25 GB", 25_000),
        ("50 GB", 50_000),
        ("100 GB", 100_000)
    ]

    @ViewBuilder
    private var offlineCacheSection: some View {
        let currentMB = backup.config.offlineCacheLimitMB
        let hasPreset = Self.offlineCachePresetsMB.contains { $0.mb == currentMB }

        Section("Offline Pre-Connect Cache") {
            Picker(
                "Cache limit while drive is disconnected",
                selection: Binding(
                    get: { backup.config.offlineCacheLimitMB },
                    set: { backup.setOfflineCacheLimitMB($0) }
                )
            ) {
                ForEach(Self.offlineCachePresetsMB, id: \.mb) { preset in
                    Text(preset.label).tag(preset.mb)
                }
                if !hasPreset {
                    let customStr = ByteCountFormatter.string(
                        fromByteCount: Int64(currentMB) * 1_000_000,
                        countStyle: .file
                    )
                    Text(customStr).tag(currentMB)
                }
            }

            if currentMB > 0 || backup.offlineCacheBytes > 0 {
                LabeledContent("Staged on this Mac") {
                    let usedStr = ByteCountFormatter.string(fromByteCount: backup.offlineCacheBytes, countStyle: .file)
                    let itemLabel = backup.offlineCacheItemCount == 1 ? "item" : "items"
                    if backup.offlineCacheLimitBytes > 0 {
                        let limitStr = ByteCountFormatter.string(fromByteCount: backup.offlineCacheLimitBytes, countStyle: .file)
                        Text("\(usedStr) of \(limitStr) • \(backup.offlineCacheItemCount) \(itemLabel)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("\(usedStr) • \(backup.offlineCacheItemCount) \(itemLabel)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                if backup.offlineCacheLimitBytes > 0 {
                    let capFraction = min(1.0, Double(backup.offlineCacheBytes) / Double(max(1, backup.offlineCacheLimitBytes)))
                    ProgressView(value: capFraction, total: 1)
                        .progressViewStyle(.linear)
                        .tint(accent.color)
                }

                if backup.offlineCacheState == .caching, let prog = backup.offlineCacheProgress {
                    VStack(alignment: .leading, spacing: 5) {
                        ProgressView(value: prog.fraction, total: 1)
                            .progressViewStyle(.linear)
                            .tint(accent.color)
                        HStack(spacing: 8) {
                            Text(prog.currentItemName ?? "Caching pending files…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            let pct = Int((prog.fraction * 100).rounded())
                            Text("\(prog.completedItems)/\(max(1, prog.totalItems)) (\(pct)%)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                } else if case .pausedWaitingForNetwork(let reason) = backup.offlineCacheState {
                    Label(
                        reason == .waitingForNetwork
                            ? "Pre-caching paused — waiting for internet connection."
                            : "Pre-caching paused while on Low Data Mode or Hotspot.",
                        systemImage: reason == .waitingForNetwork ? "wifi.slash" : "antenna.radiowaves.left.and.right.slash"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                } else if case .failed(let msg) = backup.offlineCacheState {
                    Label(msg, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if backup.offlineCacheSkippedOversizedCount > 0 {
                    let count = backup.offlineCacheSkippedOversizedCount
                    Label(
                        "\(count) pending \(count == 1 ? "file exceeds" : "files exceed") the cache limit and will wait until your drive connects.",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if backup.hasDestination && (!backup.isDriveConnected || backup.offlineCacheBytes > 0) {
                    HStack(spacing: 10) {
                        if !backup.isDriveConnected {
                            if backup.offlineCacheState == .caching {
                                Button {
                                    backup.pauseOfflineCaching()
                                } label: {
                                    Label("Pause Caching", systemImage: "pause.fill")
                                }
                            } else if currentMB > 0 && backup.offlineCacheQueuedCount > 0 {
                                Button {
                                    backup.startOfflineCaching(userInitiated: true)
                                } label: {
                                    Label(
                                        backup.offlineCacheState == .pausedByUser ? "Resume Caching" : "Cache Now",
                                        systemImage: "icloud.and.arrow.down"
                                    )
                                }
                            }
                        }

                        Spacer()

                        if backup.offlineCacheBytes > 0 {
                            Button("Clear Cache", role: .destructive) {
                                backup.clearOfflineCache()
                            }
                            .disabled(backup.state == .backingUp)
                        }
                    }
                }
            }

            Text("When your external drive is disconnected, Cloud Gallery pre-downloads pending cloud and library files up to this limit onto your Mac. As soon as your drive reconnects, cached files are flushed to the drive first and cleared from local cache.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var maintenanceSection: some View {
        Section("Maintenance") {
            HStack(spacing: 10) {
                Button {
                    Task { await backup.verifyDriveFiles() }
                } label: {
                    Label("Verify Drive Files", systemImage: "checkmark.shield")
                }
                .disabled(!backup.isDriveConnected || backup.state.isBusy || backup.isVerifyingDrive)

                if backup.isVerifyingDrive {
                    MinimalLoader(size: 13, lineWidth: 1.5)
                    Text("Checking files & checksums…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("View Activity Log…") {
                    showActivityLog = true
                }
            }

            if let verify = backup.lastVerificationSummary, !backup.isVerifyingDrive {
                let hasIssues = verify.missingFiles > 0 || verify.mismatchedFiles > 0
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: hasIssues ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(hasIssues ? .orange : .green)
                        Text(verificationSummaryText(verify))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !verify.details.isEmpty {
                            Button(showVerifyDetails ? "Hide Details" : "Details") {
                                showVerifyDetails.toggle()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    if showVerifyDetails && !verify.details.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(verify.details, id: \.self) { detail in
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }

            HStack {
                Button("Reset Backup History…") {
                    showResetAlert = true
                }
                .disabled(backup.state.isBusy || backup.isVerifyingDrive)

                Spacer()

                Button("Disconnect Drive", role: .destructive) {
                    backup.clearDestination()
                }
            }
        }
    }

    private var statusLabelColor: Color {
        switch backup.state {
        case .paused, .failed: .orange
        case .idle: backup.isDriveConnected ? .secondary : .orange
        default: .secondary
        }
    }

    private var pendingBreakdownText: String {
        var parts: [String] = []
        if diff.newCount > 0 { parts.append("\(diff.newCount) new") }
        if diff.updatedCount > 0 { parts.append("\(diff.updatedCount) updated") }
        if diff.movedCount > 0 { parts.append("\(diff.movedCount) moved") }
        if diff.missingOnDriveCount > 0 { parts.append("\(diff.missingOnDriveCount) missing") }
        if backup.config.mirrorDeletions && diff.removedFromLibraryCount > 0 {
            parts.append("\(diff.removedFromLibraryCount) to remove")
        }
        return parts.joined(separator: ", ")
    }

    private func progressLeftCaption(_ prog: BackupRunProgress) -> String {
        if case .paused(let reason) = backup.state {
            let suffix: String
            switch reason {
            case .user: suffix = "Paused"
            case .driveDisconnected: suffix = "Drive disconnected"
            case .waitingForCharger: suffix = "Waiting for charger"
            case .waitingForNetwork: suffix = "Waiting for internet"
            case .waitingForUnmeteredNetwork: suffix = "Low Data Mode / Hotspot"
            }
            if let name = prog.currentItemName {
                return "\(suffix) — \(name)"
            }
            return suffix
        }
        return prog.currentItemName ?? "Preparing…"
    }

    private func verificationSummaryText(_ verify: BackupVerificationSummary) -> String {
        let issues = verify.missingFiles + verify.mismatchedFiles
        if issues == 0 {
            return "Verified \(verify.checkedFiles) files (\(verify.verifiedHashes) checksums matched, \(verify.unhashedBackfilled) newly hashed)."
        }
        return "Checked \(verify.checkedFiles) files: \(verify.missingFiles) missing/resized, \(verify.mismatchedFiles) checksum mismatches."
    }

    private func progressRightCaption(_ prog: BackupRunProgress) -> String {
        let pct = Int((prog.fraction * 100).rounded())
        if prog.totalBytes > 0 {
            let doneBytes = prog.completedBytes + min(prog.currentItemBytesTransferred, prog.currentItemTotalBytes)
            let doneStr = ByteCountFormatter.string(fromByteCount: doneBytes, countStyle: .file)
            let totalStr = ByteCountFormatter.string(fromByteCount: prog.totalBytes, countStyle: .file)
            return "\(prog.completedItems)/\(prog.totalItems) • \(doneStr) of \(totalStr) (\(pct)%)"
        }
        return "\(prog.completedItems)/\(prog.totalItems) (\(pct)%)"
    }

    private func runSummaryText(_ summary: BackupRunSummary) -> String {
        var parts: [String] = []
        if summary.copiedItems > 0 { parts.append("\(summary.copiedItems) copied") }
        if summary.updatedItems > 0 { parts.append("\(summary.updatedItems) updated") }
        if summary.movedItems > 0 { parts.append("\(summary.movedItems) moved") }
        if summary.removedItems > 0 { parts.append("\(summary.removedItems) removed") }
        if summary.failedCount > 0 { parts.append("\(summary.failedCount) failed") }
        let transferred = ByteCountFormatter.string(fromByteCount: summary.bytesTransferred, countStyle: .file)
        if parts.isEmpty {
            return "Checked \(summary.finishedAt.formatted(date: .omitted, time: .shortened)) — already up to date."
        }
        return "Last run (\(transferred)): " + parts.joined(separator: ", ") + "."
    }
}

/// Concise status summary string used by both the menu-bar and toolbar Drive Backup menus.
@MainActor
func driveBackupMenuStatusSummary(_ backup: BackupManager) -> String {
    guard backup.hasDestination, let drive = backup.driveInfo else {
        return "No backup drive selected"
    }
    let name = drive.displayName
    switch backup.state {
    case .backingUp:
        if let p = backup.progress {
            let pct = Int((p.fraction * 100).rounded())
            return "\(name) — Backing up \(p.completedItems)/\(max(1, p.totalItems)) (\(pct)%)"
        }
        return "\(name) — Backing up…"
    case .scanning:
        return "\(name) — Scanning for changes…"
    case .paused(let reason):
        switch reason {
        case .user: return "\(name) — Paused"
        case .driveDisconnected: return "\(name) — Disconnected (paused)"
        case .waitingForCharger: return "\(name) — Waiting for charger"
        case .waitingForNetwork: return "\(name) — Waiting for internet"
        case .waitingForUnmeteredNetwork: return "\(name) — Paused (Low Data / Hotspot)"
        }
    case .failed(let msg):
        return "\(name) — \(msg)"
    case .idle, .completed:
        if !backup.isDriveConnected {
            if backup.offlineCacheState == .caching {
                return "\(name) — Disconnected (pre-caching…)"
            }
            if case .pausedWaitingForNetwork(let reason) = backup.offlineCacheState {
                return reason == .waitingForNetwork
                    ? "\(name) — Disconnected (cache waiting for internet)"
                    : "\(name) — Disconnected (cache paused on hotspot)"
            }
            if backup.offlineCacheBytes > 0 {
                let cachedStr = ByteCountFormatter.string(fromByteCount: backup.offlineCacheBytes, countStyle: .file)
                return "\(name) — Disconnected (\(cachedStr) cached)"
            }
            return "\(name) — Disconnected"
        }
        let pending = backup.diff.pendingActionCount(mirrorDeletions: backup.config.mirrorDeletions)
        return pending == 0
            ? "\(name) — Up to date"
            : "\(name) — \(pending) \(pending == 1 ? "change" : "changes") ready"
    }
}

private struct BackupActivityLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var logText = ""
    @State private var isLoading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Backup Activity Log")
                    .font(.headline)
                Spacer()
                Button("Refresh") {
                    loadLog()
                }
                .controlSize(.small)
                Button("Clear", role: .destructive) {
                    Task {
                        await BackupActivityLog.shared.clear()
                        logText = ""
                    }
                }
                .controlSize(.small)
                .disabled(logText.isEmpty)
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.small)
            }

            if isLoading {
                HStack(spacing: 8) {
                    MinimalLoader(size: 14, lineWidth: 1.5)
                    Text("Loading log…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if logText.isEmpty {
                Text("No backup activity recorded yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Text(logText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(18)
        .frame(width: 620, height: 420)
        .task {
            loadLog()
        }
    }

    private func loadLog() {
        isLoading = true
        Task {
            let text = await BackupActivityLog.shared.readRecent(maxLines: 300)
            await MainActor.run {
                logText = text
                isLoading = false
            }
        }
    }
}
