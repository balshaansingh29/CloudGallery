import AppKit
import SwiftUI

struct UpdaterModalView: View {
    @Bindable var updater: AppUpdater

    var body: some View {
        Group {
            switch updater.activeSheet {
            case .changelog:
                ChangelogView(updater: updater)
            case .update, nil:
                UpdateSheetView(updater: updater)
            }
        }
        .animation(.fluid, value: updater.activeSheet)
    }
}

struct UpdateSheetView: View {
    @Bindable var updater: AppUpdater

    private var activeRelease: AppRelease? {
        switch updater.state {
        case .available(let r), .downloading(let r, _), .verifying(let r), .installing(let r):
            return r
        default:
            return updater.availableRelease
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header

            contentBody

            footer
        }
        .padding(24)
        .frame(width: 490)
        .animation(.fluid, value: updater.state)
        .task {
            if updater.state == .idle {
                await updater.checkForUpdates(userInitiated: true, from: updater.sheetHost)
            }
        }
        .updateConfirmationAlert(updater: updater, isActive: updater.activeSheet == .update)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 54, height: 54)

            VStack(alignment: .leading, spacing: 3) {
                Text(headline)
                    .font(.title3.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var headline: String {
        switch updater.state {
        case .checking:
            return "Checking for Updates…"
        case .upToDate:
            return "You're Up to Date"
        case .available(let release):
            return "\(release.title) is Available"
        case .downloading(let release, _):
            return "Downloading \(release.tagName)…"
        case .verifying:
            return "Verifying Update…"
        case .installing:
            return "Installing & Relaunching…"
        case .error:
            return "Update Check Failed"
        case .idle:
            return "Software Update"
        }
    }

    private var subtitle: String {
        if let release = activeRelease {
            if release.assetSize > 0 {
                let sizeText = ByteCountFormatter.string(fromByteCount: release.assetSize, countStyle: .file)
                return "Version \(updater.currentVersion) → \(release.version) (\(sizeText))"
            }
            return "Version \(updater.currentVersion) → \(release.version)"
        }
        return "Cloud Gallery \(updater.currentVersion)"
    }

    @ViewBuilder
    private var contentBody: some View {
        switch updater.state {
        case .checking:
            HStack(spacing: 12) {
                MinimalLoader(size: 18, lineWidth: 1.8)
                Text("Contacting GitHub Releases…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .upToDate(let date):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cloud Gallery \(updater.currentVersion) is the latest version.")
                        .font(.callout.weight(.medium))
                    Text("Last checked \(date.formatted(date: .omitted, time: .shortened)).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .available(let release):
            releaseNotesBox(for: release)

        case .downloading(let release, let progress):
            VStack(alignment: .leading, spacing: 10) {
                ProgressView(value: progress) {
                    HStack {
                        Text("Downloading \(release.assetName)")
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .progressViewStyle(.linear)

                Text("Cloud Gallery will verify the disk image, replace the app, and relaunch automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .verifying:
            HStack(spacing: 12) {
                MinimalLoader(size: 18, lineWidth: 1.8)
                Text("Checking integrity of the downloaded package…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .installing:
            HStack(spacing: 12) {
                MinimalLoader(size: 18, lineWidth: 1.8)
                Text("Copying CloudGallery.app and restarting…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .error(let message):
            VStack(alignment: .leading, spacing: 8) {
                Label("Could not complete the update", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private func releaseNotesBox(for release: AppRelease) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("What's New")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Changelog…") {
                    updater.presentChangelog(from: updater.sheetHost)
                }
                .buttonStyle(.link)
                .font(.caption)
            }

            ScrollView {
                ReleaseNotesView(markdown: release.notes)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 110, idealHeight: 170, maxHeight: 220)
        }
        .padding(14)
        .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var footer: some View {
        HStack {
            switch updater.state {
            case .available(let release):
                Button("Skip This Version") {
                    updater.skip(release)
                }
                Link("Release Page", destination: release.releasePageURL)
                    .font(.callout)
                    .padding(.leading, 4)
                Spacer()
                Button("Later") {
                    updater.dismissSheet()
                }
                Button("Install & Relaunch") {
                    updater.requestInstall(release, from: updater.sheetHost)
                }
                .prominentGlassButton()

            case .downloading:
                Spacer()
                Button("Cancel") {
                    updater.cancelActiveDownload()
                }

            case .verifying, .installing, .checking:
                Spacer()
                Button("Hide") {
                    updater.dismissSheet()
                }

            case .error:
                Button("Changelog…") {
                    updater.presentChangelog(from: updater.sheetHost)
                }
                if let release = updater.availableRelease {
                    Link("Download Manually", destination: release.releasePageURL)
                        .font(.callout)
                        .padding(.leading, 4)
                }
                Spacer()
                Button("Close") {
                    updater.dismissSheet()
                }
                Button("Try Again") {
                    Task {
                        if let release = updater.availableRelease {
                            updater.requestInstall(release, from: updater.sheetHost)
                        } else {
                            await updater.checkForUpdates(userInitiated: true, from: updater.sheetHost)
                        }
                    }
                }
                .prominentGlassButton()

            case .upToDate, .idle:
                Button("Changelog…") {
                    updater.presentChangelog(from: updater.sheetHost)
                }
                Spacer()
                Button("Check Again") {
                    Task { await updater.checkForUpdates(userInitiated: true, from: updater.sheetHost) }
                }
                Button("Done") {
                    updater.dismissSheet()
                }
                .prominentGlassButton()
            }
        }
    }
}

struct ChangelogView: View {
    @Bindable var updater: AppUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 54, height: 54)

                VStack(alignment: .leading, spacing: 3) {
                    Text(updater.isPostUpdateChangelog ? "What's New in \(updater.currentVersion)" : "Changelog")
                        .font(.title3.weight(.semibold))
                    if updater.isPostUpdateChangelog {
                        if let prev = updater.updatedFromVersion {
                            Text("Updated from \(prev) → \(updater.currentVersion)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Cloud Gallery \(updater.currentVersion) • Recently Updated")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Cloud Gallery \(updater.currentVersion) • Release History")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()

                Button {
                    Task { await updater.loadChangelog(force: true) }
                } label: {
                    if updater.isLoadingChangelog {
                        MinimalLoader(size: 13, lineWidth: 1.5)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                }
                .disabled(updater.isLoadingChangelog)
                .help("Reload release notes from GitHub")
            }

            changelogBody

            HStack {
                if updater.returnToUpdateAfterChangelog {
                    Button {
                        updater.presentSheet(.update, preferredHost: updater.sheetHost)
                    } label: {
                        Label("Back to Update", systemImage: "chevron.left")
                    }
                } else if let url = URL(string: "https://github.com/\(AppUpdater.repoSlug)/releases") {
                    Link("All Releases on GitHub", destination: url)
                        .font(.callout)
                }
                Spacer()
                Button("Check for Updates…") {
                    Task { await updater.checkForUpdates(userInitiated: true, from: updater.sheetHost) }
                }
                .disabled(updater.state.isBusy)
                Button("Done") {
                    updater.dismissSheet()
                }
                .prominentGlassButton()
            }
        }
        .padding(24)
        .frame(width: 560)
        .task {
            if (updater.releaseHistory.isEmpty || updater.changelogError != nil) && !updater.isLoadingChangelog {
                await updater.loadChangelog(force: updater.releaseHistory.isEmpty)
            }
        }
        .updateConfirmationAlert(updater: updater, isActive: updater.activeSheet == .changelog)
    }

    @ViewBuilder
    private var changelogBody: some View {
        if updater.isLoadingChangelog && updater.releaseHistory.isEmpty {
            HStack(spacing: 12) {
                MinimalLoader(size: 18, lineWidth: 1.8)
                Text("Loading release notes from GitHub…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if let error = updater.changelogError, updater.releaseHistory.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Label("Couldn't load changelog", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Try Again") {
                    Task { await updater.loadChangelog(force: true) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if updater.releaseHistory.isEmpty {
            Text("No published releases found.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(updater.releaseHistory.enumerated()), id: \.element.id) { index, release in
                        releaseCard(release, isLatest: index == 0)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 340)
        }
    }

    @ViewBuilder
    private func releaseCard(_ release: AppRelease, isLatest: Bool) -> some View {
        let isInstalled = release.version == updater.currentVersion
        let isNewer = AppUpdater.isVersion(release.version, newerThan: updater.currentVersion)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(release.title)
                    .font(.headline)

                if isInstalled {
                    badge(updater.isPostUpdateChangelog ? "Installed • New" : "Installed", tint: .green)
                } else if isNewer {
                    badge("Update Available", tint: .accentColor)
                } else if isLatest {
                    badge("Latest", tint: .secondary)
                }

                Spacer()

                if let date = release.publishedAt {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if isNewer, release.downloadURL != nil {
                    Button("Install") {
                        updater.requestInstall(release, from: updater.sheetHost)
                    }
                    .controlSize(.small)
                    .prominentGlassButton()
                }
            }

            ReleaseNotesView(markdown: release.notes)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            if updater.isPostUpdateChangelog && isInstalled {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.green.opacity(0.45), lineWidth: 1)
            }
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}

struct ReleaseNotesView: View {
    let markdown: String

    private enum Block: Identifiable {
        case heading(Int, String)
        case bullet(Int, String)
        case paragraph(Int, String)

        var id: Int {
            switch self {
            case .heading(let i, _), .bullet(let i, _), .paragraph(let i, _):
                return i
            }
        }
    }

    private var blocks: [Block] {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return [.paragraph(0, "Bug fixes and performance improvements.")]
        }

        var result: [Block] = []
        for (idx, rawLine) in trimmed.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                let title = line.drop(while: { $0 == "#" || $0 == " " })
                if !title.isEmpty {
                    result.append(.heading(idx, String(title)))
                }
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                let item = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !item.isEmpty {
                    result.append(.bullet(idx, item))
                }
            } else {
                result.append(.paragraph(idx, line))
            }
        }
        return result.isEmpty ? [.paragraph(0, "Bug fixes and performance improvements.")] : result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let text):
                    Text(inlineMarkdown(text))
                        .font(.subheadline.weight(.semibold))
                        .padding(.top, 2)
                case .bullet(_, let text):
                    HStack(alignment: .top, spacing: 7) {
                        Text("•")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(inlineMarkdown(text))
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                case .paragraph(_, let text):
                    Text(inlineMarkdown(text))
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func inlineMarkdown(_ raw: String) -> AttributedString {
        (try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        )) ?? AttributedString(raw)
    }
}

extension AppUpdater {
    func modalBinding(for host: UpdaterSheetHost) -> Binding<Bool> {
        Binding(
            get: { self.sheetHost == host && self.activeSheet != nil },
            set: { presented in
                if !presented && self.sheetHost == host {
                    self.activeSheet = nil
                    self.returnToUpdateAfterChangelog = false
                    self.isPostUpdateChangelog = false
                }
            }
        )
    }

    func sheetBinding(for host: UpdaterSheetHost) -> Binding<UpdaterSheet?> {
        Binding(
            get: { self.sheetHost == host ? self.activeSheet : nil },
            set: { newValue in
                if self.sheetHost == host {
                    self.activeSheet = newValue
                }
            }
        )
    }
}

extension View {
    func updateConfirmationAlert(updater: AppUpdater, isActive: Bool) -> some View {
        let release = updater.pendingInstallConfirmation
        let isPresented = Binding<Bool>(
            get: { isActive && updater.pendingInstallConfirmation != nil },
            set: { if !$0 { updater.pendingInstallConfirmation = nil } }
        )
        return alert(
            release.map { "Install \($0.title)?" } ?? "Install Update?",
            isPresented: isPresented,
            presenting: release
        ) { _ in
            Button("Cancel", role: .cancel) {
                updater.pendingInstallConfirmation = nil
            }
            Button("Install & Relaunch") {
                updater.confirmPendingInstall()
            }
        } message: { rel in
            let size = rel.assetSize > 0
                ? " (\(ByteCountFormatter.string(fromByteCount: rel.assetSize, countStyle: .file)))"
                : ""
            Text("Cloud Gallery \(rel.version)\(size) will be downloaded, verified, installed over the current app, and relaunched automatically.")
        }
    }

    func trackWindow(_ onResolve: @escaping @MainActor (NSWindow) -> Void) -> some View {
        background(WindowTrackerView(onResolve: onResolve))
    }
}

private struct WindowTrackerView: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            if let window = view?.window {
                WindowChrome.configure(window)
                onResolve(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            if let window = nsView?.window {
                WindowChrome.configure(window)
                onResolve(window)
            }
        }
    }
}
