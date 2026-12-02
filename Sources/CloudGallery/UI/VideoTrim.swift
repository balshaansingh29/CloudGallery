import AppKit
import AVFoundation
import AVKit
import SwiftUI

/// Lossless video trimming: pick a start and end, then save a copy or replace the original.
struct VideoTrimView: View {
    let item: MediaItem
    @Environment(LibraryStore.self) private var store

    @State private var player: AVPlayer?
    @State private var duration: Double = 0
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var boundaryToken: Any?
    @State private var isSaving = false
    @State private var confirmReplace = false
    @State private var errorText: String?
    @FocusState private var focused: Bool

    private var account: Account? { store.account(for: item) }
    private var isFolderSource: Bool { account?.kind == .local }
    private var isTrimmed: Bool { start > 0.05 || (duration > 0 && end < duration - 0.05) }

    var body: some View {
        ZStack {
            Color.black.opacity(0.97).ignoresSafeArea()

            VStack(spacing: 14) {
                Spacer().frame(height: 56)

                if let player {
                    NativeVideoPlayer(player: player, controlsStyle: .inline)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal, 24)
                } else {
                    MinimalLoader(size: 30, color: .white).frame(maxHeight: .infinity)
                }

                controls
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
            }

            VStack {
                topBar
                Spacer()
            }
        }
        .environment(\.colorScheme, .dark)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.escape) { store.endEditing(); return .handled }
        .onAppear { focused = true }
        .onDisappear { teardown() }
        .task(id: item.id) { await load() }
        .confirmationDialog("Replace the original video?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace Original", role: .destructive) { Task { await save(.replace) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The original is moved to the Trash, so you can put it back if you change your mind.")
        }
    }

    // MARK: Chrome

    private var topBar: some View {
        GlassGroup(spacing: 16) {
            HStack(spacing: 12) {
                Button { store.endEditing() } label: {
                    Text("Cancel").padding(.horizontal, 6).frame(height: 38)
                }
                .buttonStyle(.pressable)
                .glassSurface(in: Capsule(), interactive: true)

                Text("Trim").font(.headline)
                Text(item.name).font(.callout).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                Spacer()

                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange).lineLimit(1)
                }
                if isSaving { MinimalLoader(size: 14, lineWidth: 1.6, color: .white) }

                Menu {
                    if isFolderSource {
                        Button("Save Trimmed Copy") { Task { await save(.copy) } }
                        Button("Replace Original…") { confirmReplace = true }
                    } else {
                        Button("Export…") { Task { await save(.export) } }
                    }
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                        .padding(.horizontal, 10)
                        .frame(height: 38)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .glassSurface(in: Capsule(), interactive: true)
                .disabled(!isTrimmed || isSaving)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Start").frame(width: 44, alignment: .leading)
                Slider(value: $start, in: 0...max(duration, 0.1))
                    .onChange(of: start) {
                        if start > end - 0.2 { start = max(0, end - 0.2) }
                        seek(to: start)
                    }
                Text(Self.timeString(start)).monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            HStack {
                Text("End").frame(width: 44, alignment: .leading)
                Slider(value: $end, in: 0...max(duration, 0.1))
                    .onChange(of: end) {
                        if end < start + 0.2 { end = min(duration, start + 0.2) }
                        installBoundary()
                    }
                Text(Self.timeString(end)).monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            HStack {
                Button { playSelection() } label: { Label("Play Selection", systemImage: "play.fill") }
                Button("Reset") { start = 0; end = duration; seek(to: 0) }
                    .disabled(!isTrimmed)
                Spacer()
                Text("Length \(Self.timeString(max(end - start, 0)))")
                    .monospacedDigit().foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(16)
        .glassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .foregroundStyle(.white)
    }

    // MARK: Playback

    @MainActor
    private func load() async {
        guard let account else { errorText = "This source is no longer connected."; return }
        do {
            let access = try await MediaLoader.shared.streamingAccess(for: item, account: account)
            let options: [String: Any]? = access.headers.isEmpty
                ? nil : ["AVURLAssetHTTPHeaderFieldsKey": access.headers]
            let asset = AVURLAsset(url: access.url, options: options)
            let length = try await asset.load(.duration).seconds
            guard length.isFinite, length > 0 else { throw GalleryError.unsupported("Couldn't read this video's length.") }
            duration = length
            start = 0
            end = length
            player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func playSelection() {
        guard let player else { return }
        installBoundary()
        seek(to: start)
        player.play()
    }

    /// Pauses playback when it reaches the End handle.
    private func installBoundary() {
        guard let player else { return }
        if let token = boundaryToken { player.removeTimeObserver(token); boundaryToken = nil }
        let time = NSValue(time: CMTime(seconds: end, preferredTimescale: 600))
        boundaryToken = player.addBoundaryTimeObserver(forTimes: [time], queue: .main) { [weak player] in
            player?.pause()
        }
    }

    private func teardown() {
        if let token = boundaryToken { player?.removeTimeObserver(token); boundaryToken = nil }
        player?.pause()
    }

    // MARK: Saving

    @MainActor
    private func save(_ mode: SaveMode) async {
        guard let account else { return }
        errorText = nil
        isSaving = true
        defer { isSaving = false }
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                end: CMTime(seconds: end, preferredTimescale: 600))
        do {
            try await EditSaver.saveTrim(item: item, account: account, range: range, mode: mode)
            if account.kind == .local { store.sync(account) }
            store.endEditing()
        } catch GalleryError.cancelled {
            // user dismissed the save panel
        } catch {
            errorText = error.localizedDescription
        }
    }

    private static func timeString(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Chooses the right editor for the item.
struct EditorHost: View {
    let item: MediaItem

    var body: some View {
        switch item.kind {
        case .photo: PhotoEditorView(item: item)
        case .video: VideoTrimView(item: item)
        }
    }
}
