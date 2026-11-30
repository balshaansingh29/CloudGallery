import AppKit
import SwiftUI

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
        .frame(width: 480)
        .animation(.fluid, value: updater.state)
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
            let sizeText = ByteCountFormatter.string(fromByteCount: release.assetSize, countStyle: .file)
            return "Version \(updater.currentVersion) → \(release.version) (\(sizeText))"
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
            Text("What's New")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ScrollView {
                Text(release.notes.isEmpty ? "Bug fixes and performance improvements." : release.notes)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 170)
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
                    updater.showUpdateSheet = false
                }
                Button("Install & Relaunch") {
                    Task { await updater.downloadAndInstall(release) }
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
                    updater.showUpdateSheet = false
                }

            case .error:
                if let release = updater.availableRelease {
                    Link("Download Manually", destination: release.releasePageURL)
                        .font(.callout)
                }
                Spacer()
                Button("Close") {
                    updater.showUpdateSheet = false
                }
                Button("Try Again") {
                    Task {
                        if let release = updater.availableRelease {
                            await updater.downloadAndInstall(release)
                        } else {
                            await updater.checkForUpdates(userInitiated: true)
                        }
                    }
                }
                .prominentGlassButton()

            case .upToDate, .idle:
                Spacer()
                Button("Check Again") {
                    Task { await updater.checkForUpdates(userInitiated: true) }
                }
                Button("Done") {
                    updater.showUpdateSheet = false
                }
                .prominentGlassButton()
            }
        }
    }
}
