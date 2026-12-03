import AppKit
import AVKit
import SwiftUI

struct ViewerView: View {
    let item: MediaItem
    @Environment(LibraryStore.self) private var store

    @State private var image: NSImage?
    @State private var player: AVPlayer?
    @State private var errorText: String?
    @State private var isLoading = true
    @State private var drag: CGSize = .zero
    @State private var scrollMonitor: Any?
    @State private var scrollAccum: CGSize = .zero
    @State private var scrollArmed = true
    @State private var showInfo = false
    @State private var highlightedFaceRect: CGRect?
    @State private var livePlayer: AVPlayer?
    @State private var isPlayingLive = false
    @State private var showFilmstrip = true
    @State private var pointerInBottomZone = false
    @State private var filmstripHideTask: Task<Void, Never>?
    @State private var mouseMonitor: Any?
    @FocusState private var focused: Bool

    /// Follows the pointer 1:1, except past the first/last photo or when pulling up, where it resists.
    private var dragOffset: CGSize {
        let towards = drag.width < 0 ? 1 : -1
        let atEdge = store.neighbor(of: item, delta: towards) == nil
        return CGSize(width: atEdge ? rubberBand(drag.width) : drag.width,
                      height: drag.height < 0 ? rubberBand(drag.height, limit: 90) : drag.height)
    }

    private var liveVideo: MediaItem? { store.liveVideo(for: item) }

    var body: some View {
        ZStack {
            Color.black.opacity(0.96 - min(max(drag.height, 0) / 700, 0.5)).ignoresSafeArea()

            HStack(spacing: 0) {
                ZStack {
                    if let player {
                        NativeVideoPlayer(player: player)
                    } else if let image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .overlay {
                                if let r = highlightedFaceRect {
                                    GeometryReader { imgGeo in
                                        let box = CGRect(
                                            x: r.minX * imgGeo.size.width,
                                            y: (1 - r.maxY) * imgGeo.size.height,
                                            width: r.width * imgGeo.size.width,
                                            height: r.height * imgGeo.size.height
                                        )
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(Color.yellow, lineWidth: 2.5)
                                            .shadow(color: .black.opacity(0.65), radius: 3)
                                            .frame(width: max(14, box.width), height: max(14, box.height))
                                            .position(x: box.midX, y: box.midY)
                                    }
                                    .allowsHitTesting(false)
                                }
                            }
                            .padding(EdgeInsets(top: 24, leading: 24, bottom: 28, trailing: 24))
                            .id(item.id)
                            .transition(.asymmetric(
                                insertion: .move(edge: store.stepDirection > 0 ? .trailing : .leading).combined(with: .opacity),
                                removal: .move(edge: store.stepDirection > 0 ? .leading : .trailing).combined(with: .opacity)))
                            .offset(x: dragOffset.width, y: dragOffset.height)
                            .scaleEffect(1 - min(max(drag.height, 0) / 1000, 0.25))
                            // Press and hold the photo to play it, like on iOS.
                            .onLongPressGesture(minimumDuration: 0.2, pressing: { down in
                                if down { playLive() } else { stopLive() }
                            }, perform: {})
                    }
                    if isPlayingLive, let livePlayer {
                        LivePlayerView(player: livePlayer)
                            .padding(EdgeInsets(top: 24, leading: 24, bottom: 28, trailing: 24))
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                    if isLoading {
                        MinimalLoader(size: 30, color: .white).transition(.opacity)
                    }
                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.white)
                            .padding(12)
                            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            var t = Transaction(); t.disablesAnimations = true     // 1:1 with the pointer
                            withTransaction(t) { drag = value.translation }
                        }
                        .onEnded { value in
                            // Decide from where the motion would come to rest, not just where it stopped.
                            let w = value.predictedEndTranslation.width, h = value.predictedEndTranslation.height
                            let moved = abs(value.translation.width) > 8 || abs(value.translation.height) > 8
                            var carriedMomentum = false
                            if moved, abs(h) > abs(w) * 1.2 {
                                if h > 260 { store.closeViewer(); carriedMomentum = true }
                                else if h < -200 { withAnimation(.fluid) { showInfo = true } }
                            } else if moved, abs(w) > 220 {
                                let delta = w < 0 ? 1 : -1
                                if store.neighbor(of: item, delta: delta) != nil {
                                    store.stepViewer(delta); carriedMomentum = true
                                }
                            }
                            withAnimation(carriedMomentum ? .fluid : .fluidBounce) { drag = .zero }
                        }
                )

                if showInfo {
                    InfoPanel(
                        item: item,
                        highlightedFaceRect: $highlightedFaceRect,
                        onSeekVideo: item.kind == .video ? { seconds in
                            guard let player else { return }
                            let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
                            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                        } : nil
                    )
                    .frame(width: 300)
                    .transition(.move(edge: .trailing))
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                topBar
                if liveVideo != nil {
                    liveBadge.padding(.leading, 18)
                }
                Spacer()
            }

            VStack(spacing: 0) {
                Spacer()
                FilmstripView()
                    .padding(.bottom, 14)
                    .offset(y: showFilmstrip ? 0 : 96)
                    .opacity(showFilmstrip ? 1 : 0)
                    .allowsHitTesting(showFilmstrip)
            }
            .animation(.fluid, value: showFilmstrip)

            HStack {
                navButton(symbol: "chevron.left", delta: -1)
                Spacer()
                navButton(symbol: "chevron.right", delta: 1)
            }
            .padding(.horizontal, 14)
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { store.stepViewer(-1); return .handled }
        .onKeyPress(.rightArrow) { store.stepViewer(1); return .handled }
        .onKeyPress(.escape) { store.closeViewer(); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "iI")) { _ in
            withAnimation(.fluid) { showInfo.toggle() }
            return .handled
        }
        .onKeyPress(.space) {
            guard let player else { return .ignored }
            if player.timeControlStatus == .playing { player.pause() } else { player.play() }
            return .handled
        }
        .animation(.easeInOut(duration: 0.2), value: showInfo)
        .animation(.easeInOut(duration: 0.15), value: isPlayingLive)
        .animation(.easeOut(duration: 0.2), value: isLoading)
        .task(id: item.id + "|" + (item.versionTag ?? "")) {
            highlightedFaceRect = nil
            await load()
        }
        .onAppear {
            focused = true
            if store.openViewerWithInfo {
                showInfo = true
                store.openViewerWithInfo = false
            }
            installScrollMonitor()
            installMouseMonitor()
            showFilmstrip = true
            scheduleFilmstripAutoHide(delay: 2.2)
        }
        .onDisappear {
            player?.pause()
            livePlayer?.pause()
            filmstripHideTask?.cancel()
            filmstripHideTask = nil
            store.pointerOverFilmstrip = false
            removeScrollMonitor()
            removeMouseMonitor()
        }
        .onChange(of: store.pointerOverFilmstrip) { _, over in
            if over {
                cancelFilmstripAutoHide()
                if !showFilmstrip { withAnimation(.fluid) { showFilmstrip = true } }
            } else if !pointerInBottomZone {
                scheduleFilmstripAutoHide(delay: 1.2)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { note in
            if let finished = note.object as? AVPlayerItem, finished === livePlayer?.currentItem {
                isPlayingLive = false
                livePlayer?.seek(to: .zero)
            }
        }
    }

    // MARK: Live Photo

    private var liveBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: "livephoto")
            Text("LIVE").font(.caption.weight(.bold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassSurface(in: Capsule(), interactive: true)
        .foregroundStyle(isPlayingLive ? Color.yellow : Color.white)
        .contentShape(Capsule())
        .onHover { inside in
            if inside { playLive() } else { stopLive() }
        }
        .onTapGesture { if isPlayingLive { stopLive() } else { playLive() } }
        .help("Hover to play, or press and hold the photo")
    }

    private func playLive() {
        guard let p = livePlayer, !isPlayingLive else { return }
        if p.currentItem?.status == .failed {
            // Pre-signed cloud links expire; fetch a fresh one and try again.
            Task { await reloadLive(thenPlay: true) }
            return
        }
        p.seek(to: .zero)
        p.play()
        isPlayingLive = true
    }

    private func stopLive() {
        livePlayer?.pause()
        livePlayer?.seek(to: .zero)
        isPlayingLive = false
    }

    /// Creates the player for the motion clip. AVPlayer streams it with range requests and starts
    /// buffering immediately, so playback begins almost instantly without downloading the file.
    @MainActor
    private func prepareLive() async {
        guard let clip = liveVideo, let account = store.account(for: item),
              let access = try? await MediaLoader.shared.streamingAccess(for: clip, account: account),
              !Task.isCancelled else { return }
        let options: [String: Any]? = access.headers.isEmpty
            ? nil : ["AVURLAssetHTTPHeaderFieldsKey": access.headers]
        let asset = AVURLAsset(url: access.url, options: options)
        let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        p.automaticallyWaitsToMinimizeStalling = false
        livePlayer = p
    }

    @MainActor
    private func reloadLive(thenPlay: Bool) async {
        await prepareLive()
        if thenPlay { playLive() }
    }

    // MARK: Chrome

    private var topBar: some View {
        GlassGroup(spacing: 16) {
            HStack(spacing: 12) {
                Button { store.closeViewer() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 38, height: 38)
                }
                .glassSurface(in: Circle(), interactive: true)
                .help("Close (Esc)")

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name).font(.headline).lineLimit(1)
                    Text(item.date.formatted(date: .complete, time: .shortened))
                        .font(.caption).foregroundStyle(.white.opacity(0.7))
                }
                Spacer()

                HStack(spacing: 18) {
                    Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) { store.toggleFavorite(item) } } label: {
                        Image(systemName: store.favorites.contains(item.id) ? "heart.fill" : "heart")
                            .symbolEffect(.bounce, value: store.favorites.contains(item.id))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .help("Favorite")

                    Button { Task { await saveCopy() } } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .help("Save a Copy…")

                    Menu {
                        AddToAlbumMenu(items: [item])
                        ShareExportButtons(items: [item])
                        Divider()
                        Button("Ignore Folder “\(store.folderDisplayName(for: item))”", systemImage: "folder.badge.minus") {
                            store.ignoreFolder(for: item)
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Share, export or add to an album")

                    Button { store.beginEditing(item) } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .help(item.kind == .photo ? "Edit" : "Trim")

                    Button { store.requestDelete([item]) } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(store.isDeleting)
                    .help("Move to Trash")

                    Button { showInfo.toggle() } label: {
                        Image(systemName: showInfo ? "info.circle.fill" : "info.circle")
                    }
                    .help("Info")
                }
                .buttonStyle(.pressable)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .glassSurface(in: Capsule(), interactive: true)
            }
        }
        .buttonStyle(.plain)
        .font(.title3)
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    /// Two-finger trackpad swipes: left/right = previous/next, up = show info, down = close.
    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard event.hasPreciseScrollingDeltas, !store.pointerOverFilmstrip else { return event }

            // Momentum events trail every swipe; ignore them so one swipe = one step.
            if !event.momentumPhase.isEmpty { return nil }
            if event.phase.contains(.began) {
                scrollAccum = .zero
                scrollArmed = true
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                scrollAccum = .zero
                scrollArmed = true
                return nil
            }
            guard scrollArmed else { return nil }

            scrollAccum.width += event.scrollingDeltaX
            scrollAccum.height += event.scrollingDeltaY
            let w = scrollAccum.width, h = scrollAccum.height

            if abs(w) > 70, abs(w) > abs(h) * 1.5 {
                store.stepViewer(w < 0 ? 1 : -1)
            } else if abs(h) > 90, abs(h) > abs(w) * 1.5 {
                if h > 0 { withAnimation(.fluid) { showInfo = true } }
                else { store.closeViewer() }
            } else {
                return nil
            }
            scrollArmed = false          // stay disarmed until the fingers lift
            scrollAccum = .zero
            return nil
        }
    }

    private func removeScrollMonitor() {
        if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
    }

    private func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
            guard store.editingItemID == nil,
                  let window = event.window ?? NSApp.keyWindow,
                  window === NSApp.keyWindow,
                  let contentView = window.contentView else { return event }
            let pt = contentView.convert(event.locationInWindow, from: nil)
            let distFromBottom = contentView.isFlipped ? (contentView.bounds.height - pt.y) : pt.y
            let hotHeight: CGFloat = showFilmstrip ? 120 : 88
            let inZone = pt.x >= 0 && pt.x <= contentView.bounds.width
                && distFromBottom >= 0 && distFromBottom <= hotHeight
            if inZone {
                pointerInBottomZone = true
                cancelFilmstripAutoHide()
                if !showFilmstrip { withAnimation(.fluid) { showFilmstrip = true } }
            } else if pointerInBottomZone {
                pointerInBottomZone = false
                if !store.pointerOverFilmstrip {
                    scheduleFilmstripAutoHide(delay: 1.2)
                }
            }
            return event
        }
    }

    private func removeMouseMonitor() {
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
    }

    private func cancelFilmstripAutoHide() {
        filmstripHideTask?.cancel()
        filmstripHideTask = nil
    }

    private func scheduleFilmstripAutoHide(delay: TimeInterval) {
        cancelFilmstripAutoHide()
        filmstripHideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard !store.pointerOverFilmstrip, !pointerInBottomZone else { return }
            withAnimation(.fluid) {
                showFilmstrip = false
            }
            store.pointerOverFilmstrip = false
        }
    }

    private func navButton(symbol: String, delta: Int) -> some View {
        Button { store.stepViewer(delta) } label: {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .frame(width: 46, height: 46)
        }
        .buttonStyle(.pressable)
        .foregroundStyle(.white)
        .glassSurface(in: Circle(), interactive: true)
    }

    // MARK: Loading

    @MainActor
    private func load() async {
        player?.pause()
        player = nil
        livePlayer?.pause()
        livePlayer = nil
        isPlayingLive = false
        image = nil
        errorText = nil
        isLoading = true

        guard let account = store.account(for: item) else {
            errorText = "This source is no longer connected."
            isLoading = false
            return
        }

        // Show the (usually cached) thumbnail immediately while the original loads.
        if let hit = ThumbnailService.shared.cachedImage(for: item) {
            image = hit
        } else if let thumb = await ThumbnailService.shared.image(for: item, account: account) {
            if !Task.isCancelled, image == nil { image = thumb }
        }

        do {
            switch item.kind {
            case .photo:
                // Streamed into memory only; nothing is written to disk.
                let full = try await MediaLoader.shared.image(for: item, account: account)
                guard !Task.isCancelled else { return }
                image = full
                isLoading = false

                // Warm the next photo so paging forward feels instant (also memory-only).
                for delta in [1, -1] {
                    if let near = store.neighbor(of: item, delta: delta), near.kind == .photo,
                       let nearAccount = store.account(for: near) {
                        Task.detached(priority: .utility) {
                            _ = try? await MediaLoader.shared.image(for: near, account: nearAccount)
                        }
                    }
                }
                if liveVideo != nil { await prepareLive() }
            case .video:
                let access = try await MediaLoader.shared.streamingAccess(for: item, account: account)
                guard !Task.isCancelled else { return }
                let options: [String: Any]? = access.headers.isEmpty
                    ? nil : ["AVURLAssetHTTPHeaderFieldsKey": access.headers]
                let asset = AVURLAsset(url: access.url, options: options)
                let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                if let pending = store.pendingViewerSeekTime, pending.itemID == item.id {
                    store.pendingViewerSeekTime = nil
                    let target = CMTime(seconds: max(0, pending.seconds), preferredTimescale: 600)
                    await p.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                }
                guard !Task.isCancelled else { return }
                player = p
                p.play()
            }
        } catch {
            if !Task.isCancelled { errorText = error.localizedDescription }
        }
        if !Task.isCancelled { isLoading = false }
    }

    @MainActor
    private func saveCopy() async {
        guard let account = store.account(for: item) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try await MediaLoader.shared.save(item, account: account, to: dest)
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct InfoPanel: View {
    let item: MediaItem
    @Binding var highlightedFaceRect: CGRect?
    var onSeekVideo: ((Double) -> Void)? = nil
    @Environment(LibraryStore.self) private var store
    @State private var faces: [ItemFacePreview] = []

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Info").font(.headline)
                row("Name", item.name)
                row("Date", item.date.formatted(date: .abbreviated, time: .shortened))
                if let w = item.width, let h = item.height { row("Dimensions", "\(w) × \(h)") }
                if item.kind == .video, let d = item.duration, d > 0 {
                    row("Duration", Self.durationLabel(d))
                }
                if let clip = store.liveVideo(for: item) {
                    row("Live Photo", "Yes — \(ByteCountFormatter.string(fromByteCount: clip.size, countStyle: .file)) motion clip")
                }
                row("Size", ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))

                let resolvedPlace = store.placeName(for: item)
                let hasGPS = PlaceKey.isValid(item.latitude, item.longitude)
                if resolvedPlace != nil || hasGPS {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Location").font(.caption).foregroundStyle(.white.opacity(0.6))
                        if let resolvedPlace, !resolvedPlace.isEmpty {
                            Text(resolvedPlace).font(.callout).textSelection(.enabled)
                        }
                        if hasGPS, let lat = item.latitude, let lon = item.longitude {
                            Text(Self.coordinateLabel(lat: lat, lon: lon))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.72))
                                .textSelection(.enabled)
                        }
                        Button {
                            store.closeViewer()
                            if let resolvedPlace,
                               let group = store.placeGroups.first(where: { $0.name.caseInsensitiveCompare(resolvedPlace) == .orderedSame }) {
                                store.selection = .place(group.name)
                            } else {
                                store.selection = .places
                            }
                        } label: {
                            Label("Open in Places", systemImage: "mappin.and.ellipse")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if let cameraText = Self.cameraDisplayName(make: item.cameraMake, model: item.cameraModel) {
                    row("Camera", cameraText)
                }
                if let lens = item.lensModel, !lens.isEmpty {
                    row("Lens", lens)
                }
                if let exposure = Self.exposureSummary(item) {
                    row("Exposure", exposure)
                }

                if let account = store.account(for: item) {
                    row("Source", "\(account.kind.title) — \(account.displayName)")
                }
                VStack(alignment: .leading, spacing: 6) {
                    row("Folder", item.folder.isEmpty ? "Top level" : item.folder)
                    Button {
                        store.ignoreFolder(for: item)
                    } label: {
                        Label("Ignore This Folder", systemImage: "folder.badge.minus")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Hide all photos from “\(store.folderDisplayName(for: item))” (restore anytime in Settings)")
                }

                if !faces.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(item.kind == .video ? "People in Video" : "People in Photo")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                            Text("\(faces.count)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.55))
                        }

                        ForEach(faces) { face in
                            facePreviewRow(face)
                        }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .glassSurface(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.top, 64)
        .padding([.trailing, .bottom], 12)
        .task(id: item.id) {
            faces = await store.facePreviews(for: item)
        }
        .onChange(of: store.people) {
            Task { faces = await store.facePreviews(for: item) }
        }
        .onDisappear { highlightedFaceRect = nil }
    }

    @ViewBuilder
    private func facePreviewRow(_ face: ItemFacePreview) -> some View {
        let matchedPerson = face.personID.flatMap { store.person(withID: $0) }
        let doubtPerson = face.doubtPersonID.flatMap { store.person(withID: $0) }
        let borderColor: Color = {
            if face.isReference { return .yellow }
            if face.isConfirmed { return .green }
            if matchedPerson != nil { return .white.opacity(0.35) }
            if doubtPerson != nil { return .orange }
            return .white.opacity(0.2)
        }()

        HStack(spacing: 10) {
            FaceCropImage(itemID: face.itemID, faceRect: face.faceRect, frameTime: face.frameTime)
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(borderColor, lineWidth: (face.isReference || face.isConfirmed || doubtPerson != nil) ? 2 : 1)
                )

            VStack(alignment: .leading, spacing: 2) {
                if let person = matchedPerson {
                    Text(store.displayName(person))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(face.isReference ? "Anchor" : (face.isConfirmed ? "Confirmed" : "Matched"))
                            .font(.caption2)
                            .foregroundStyle(face.isReference ? .yellow : (face.isConfirmed ? .green : .white.opacity(0.6)))
                        if person.doubtCount > 0 {
                            Text("• \(person.doubtCount)?")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                } else if let person = doubtPerson {
                    let pct = Int(((face.doubtConfidence ?? 0.5) * 100).rounded())
                    Text("Is this \(store.displayName(person))?")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text("\(pct)% match • borderline")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text("Unrecognized")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.8))
                    Text("Tap Assign to label")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            Spacer(minLength: 4)

            if let ft = face.frameTime, let onSeekVideo {
                Button {
                    onSeekVideo(ft)
                } label: {
                    Text(Self.timestampLabel(ft))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.14), in: Capsule())
                        .foregroundStyle(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
                .help("Jump video to \(Self.timestampLabel(ft))")
            }

            if let person = matchedPerson {
                Menu {
                    Button("Show Photos of \(store.displayName(person))") {
                        store.closeViewer()
                        store.selection = .person(person.id)
                    }
                    Button("Calibrate \(store.displayName(person))…") {
                        store.openCalibration(for: person, startAtDoubts: person.doubtCount > 0)
                    }
                    if !face.isConfirmed {
                        Button("Confirm This Is \(store.displayName(person))") {
                            Task { await store.confirmFace(face.faceID, for: person.id) }
                        }
                    }
                    Divider()
                    Button("Not \(store.displayName(person))", role: .destructive) {
                        Task { await store.rejectFace(face.faceID, from: person.id) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else if let person = doubtPerson {
                HStack(spacing: 4) {
                    Button {
                        Task { await store.confirmFace(face.faceID, for: person.id) }
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    .buttonStyle(.plain)
                    .help("Confirm \(store.displayName(person))")

                    Button {
                        Task { await store.rejectFace(face.faceID, from: person.id) }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.red.opacity(0.9))
                    }
                    .buttonStyle(.plain)
                    .help("Not \(store.displayName(person))")
                }
            } else if !store.people.isEmpty {
                Menu {
                    ForEach(store.people.prefix(15)) { p in
                        Button(store.displayName(p)) {
                            Task { await store.addReferenceFace(face.faceID, to: p.id) }
                        }
                    }
                } label: {
                    Text("Assign")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.16), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(7)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onHover { inside in
            highlightedFaceRect = inside ? face.faceRect : nil
        }
        .onTapGesture {
            if let person = matchedPerson {
                store.closeViewer()
                store.selection = .person(person.id)
            } else if let person = doubtPerson {
                store.openCalibration(for: person, startAtDoubts: true)
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.white.opacity(0.6))
            Text(value).font(.callout).textSelection(.enabled)
        }
    }

    private static func timestampLabel(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func durationLabel(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func coordinateLabel(lat: Double, lon: Double) -> String {
        let ns = lat >= 0 ? "N" : "S"
        let ew = lon >= 0 ? "E" : "W"
        return String(format: "%.4f° %@, %.4f° %@", abs(lat), ns, abs(lon), ew)
    }

    private static func cameraDisplayName(make: String?, model: String?) -> String? {
        let cleanMake = make?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanMake.isEmpty && !cleanModel.isEmpty {
            if cleanModel.lowercased().hasPrefix(cleanMake.lowercased()) {
                return cleanModel
            }
            return "\(cleanMake) \(cleanModel)"
        }
        if !cleanModel.isEmpty { return cleanModel }
        if !cleanMake.isEmpty { return cleanMake }
        return nil
    }

    private static func exposureSummary(_ item: MediaItem) -> String? {
        var parts: [String] = []
        if let fl = item.focalLength, fl > 0 {
            if abs(fl.rounded() - fl) < 0.05 {
                parts.append("\(Int(fl.rounded())) mm")
            } else {
                parts.append(String(format: "%.1f mm", fl))
            }
        }
        if let ap = item.aperture, ap > 0 {
            if abs(ap.rounded() - ap) < 0.05 {
                parts.append("ƒ/\(Int(ap.rounded()))")
            } else {
                parts.append(String(format: "ƒ/%.1f", ap))
            }
        }
        if let exp = item.exposureTime, exp > 0 {
            if exp < 0.75 {
                parts.append("1/\(max(1, Int((1.0 / exp).rounded()))) s")
            } else {
                parts.append(String(format: "%.1f s", exp))
            }
        }
        if let iso = item.iso, iso > 0 {
            parts.append("ISO \(iso)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }
}

// MARK: - AppKit video player (avoids SwiftUI _AVKit_SwiftUI.VideoPlayer crash)

struct NativeVideoPlayer: NSViewRepresentable {
    let player: AVPlayer
    var controlsStyle: AVPlayerViewControlsStyle = .floating

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = controlsStyle
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.controlsStyle != controlsStyle {
            view.controlsStyle = controlsStyle
        }
        if view.player !== player {
            view.player = player
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

// MARK: - Video layer without transport controls (for Live Photo playback)

struct LivePlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}

final class PlayerLayerView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
