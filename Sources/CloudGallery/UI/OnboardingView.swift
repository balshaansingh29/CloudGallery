import AppKit
import SwiftUI

struct OnboardingView: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var accent = SystemAccent.shared

    @State private var step = 0
    @State private var direction = 1
    @Namespace private var stepNamespace

    // Step 1 interactive state
    @State private var selectedCloudIndex = 0
    @State private var selectedHighlight = 0

    // Step 2 live source setup
    @State private var detectedFolders: [DetectedFolder] = []
    @State private var connectingLocal = false
    @State private var sourceError: String?

    // Step 3 interactive playground
    @State private var demoThumbSize: Double = 78
    @State private var demoFavorites: Set<Int> = [1, 4]
    @State private var demoPeekIndex: Int?
    @State private var demoSelectedShortcut = 0

    // Step 4 live personalization
    @AppStorage("gridSpacing") private var gridSpacing = 2.0
    @AppStorage("gridCornerRadius") private var gridCornerRadius = 0.0
    @AppStorage("glassTint") private var glassTint = true
    @AppStorage("scanFaces") private var scanFaces = true
    @AppStorage("scanOnlineVideosSlowly") private var scanOnlineVideosSlowly = false
    @AppStorage("scanOnlineVideosOnlyOnCharging") private var scanOnlineVideosOnlyOnCharging = false
    @State private var updater = AppUpdater.shared

    private let steps: [(title: String, symbol: String)] = [
        ("Welcome", "sparkles"),
        ("Sources", "icloud.and.arrow.down"),
        ("Explore", "hand.tap"),
        ("Personalize", "slider.horizontal.3")
    ]

    var body: some View {
        ZStack {
            ambientBackdrop

            VStack(spacing: 0) {
                topBar
                Divider().opacity(0.25)

                ZStack {
                    switch step {
                    case 0:
                        welcomeStep
                            .transition(stepTransition)
                    case 1:
                        sourcesStep
                            .transition(stepTransition)
                    case 2:
                        playgroundStep
                            .transition(stepTransition)
                    default:
                        personalizeStep
                            .transition(stepTransition)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

                Divider().opacity(0.25)
                bottomBar
            }
            .frame(width: 740, height: 560)
            .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 36, y: 16)
            .padding(24)
        }
        .onAppear {
            detectedFolders = LocalFolderProvider.detectSyncedFolders()
        }
        .onKeyPress(.leftArrow) {
            if step > 0 { goTo(step - 1) }
            return .handled
        }
        .onKeyPress(.rightArrow) {
            if step < steps.count - 1 { goTo(step + 1) }
            return .handled
        }
        .onKeyPress(.escape) {
            finish(startSync: false)
            return .handled
        }
        .onChange(of: scanFaces) { store.restartInsights() }
        .onChange(of: scanOnlineVideosSlowly) { store.restartInsights() }
        .onChange(of: scanOnlineVideosOnlyOnCharging) { store.handleOnlineVideoChargingStateChanged() }
    }

    private var stepTransition: AnyTransition {
        if MotionPrefs.reduced { return .opacity }
        let insertion: Edge = direction >= 0 ? .trailing : .leading
        let removal: Edge = direction >= 0 ? .leading : .trailing
        return .asymmetric(
            insertion: .move(edge: insertion).combined(with: .opacity),
            removal: .move(edge: removal).combined(with: .opacity)
        )
    }

    // MARK: - Ambient Backdrop

    private var ambientBackdrop: some View {
        ZStack {
            Color.black.opacity(0.34)
                .ignoresSafeArea()

            if !MotionPrefs.reduced {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    ZStack {
                        Circle()
                            .fill(accent.color.opacity(0.22))
                            .frame(width: 340, height: 340)
                            .blur(radius: 90)
                            .offset(x: cos(t * 0.45) * 140, y: sin(t * 0.35) * 90)

                        Circle()
                            .fill(Color.cyan.opacity(0.16))
                            .frame(width: 280, height: 280)
                            .blur(radius: 85)
                            .offset(x: sin(t * 0.38) * -150, y: cos(t * 0.5) * -80)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }

    // MARK: - Top & Bottom Chrome

    private var topBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 30, height: 30)
                Text("Cloud Gallery")
                    .font(.headline)

                Spacer()

                HStack(spacing: 4) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { idx, item in
                        Button {
                            goTo(idx)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: item.symbol)
                                    .font(.caption.weight(.semibold))
                                Text(item.title)
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .foregroundStyle(step == idx ? .white : .secondary)
                            .background {
                                if step == idx {
                                    Capsule()
                                        .fill(accent.color)
                                        .matchedGeometryEffect(id: "onboardingStepPill", in: stepNamespace)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.primary.opacity(0.06), in: Capsule())

                Spacer()

                Button("Skip") {
                    finish(startSync: !store.accounts.isEmpty)
                }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22)
            .padding(.top, 16)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(accent.color)
                        .frame(width: geo.size.width * CGFloat(step + 1) / CGFloat(steps.count))
                }
            }
            .frame(height: 3)
            .padding(.horizontal, 22)
            .padding(.bottom, 10)
            .animation(.fluid, value: step)
        }
    }

    private var bottomBar: some View {
        HStack {
            if step > 0 {
                Button {
                    goTo(step - 1)
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)
            } else {
                Text("Step 1 of \(steps.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if step == 1 && !store.accounts.isEmpty {
                Label("\(store.accounts.count) \(store.accounts.count == 1 ? "source" : "sources") ready",
                      systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            }

            Spacer()

            if step < steps.count - 1 {
                Button {
                    goTo(step + 1)
                } label: {
                    HStack(spacing: 6) {
                        Text(step == 1 && store.accounts.isEmpty ? "Continue for Now" : "Continue")
                        Image(systemName: "chevron.right")
                    }
                }
                .prominentGlassButton()
                .controlSize(.large)
            } else {
                Button {
                    finish(startSync: true)
                } label: {
                    Label("Start Exploring", systemImage: "sparkles")
                }
                .prominentGlassButton()
                .controlSize(.large)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .animation(.fluid, value: step)
        .animation(.fluid, value: store.accounts.count)
    }

    // MARK: - Step 1: Welcome

    private var welcomeStep: some View {
        let providers: [(name: String, symbol: String, color: Color, detail: String)] = [
            ("OneDrive", "cloud.fill", .blue, "Streams directly from your synced OneDrive folder or account."),
            ("Google Drive", "externaldrive.badge.icloud", .green, "Browse your Google Drive photos without downloading duplicates."),
            ("Dropbox", "shippingbox.fill", .indigo, "Instant thumbnails and on-demand full-resolution streaming."),
            ("Mac Folders", "folder.fill", .orange, "Point to any local folder or external drive right away.")
        ]
        let highlights: [(title: String, symbol: String, text: String)] = [
            ("Stream-First", "bolt.horizontal.circle.fill",
             "Full-res photos load into RAM when you open them and vanish when you move on — zero disk hoarding."),
            ("Smart Organization", "person.2.crop.square.stack.fill",
             "Live Photos pair automatically, duplicate shots are flagged, and Places cluster on an interactive map."),
            ("Private on Your Mac", "lock.shield.fill",
             "Face alignment and matching run locally with Apple Vision — your photos never leave your folders.")
        ]

        return VStack(spacing: 20) {
            Spacer(minLength: 4)

            TimelineView(.animation(minimumInterval: MotionPrefs.reduced ? 1.0 : 1.0 / 30.0)) { context in
                let t = MotionPrefs.reduced ? 0.0 : context.date.timeIntervalSinceReferenceDate
                ZStack {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(accent.color.opacity(0.08))
                        .frame(width: 580, height: 158)
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(accent.color.opacity(0.18), lineWidth: 1)
                        )

                    HStack(spacing: 16) {
                        ForEach(Array(providers.enumerated()), id: \.offset) { idx, p in
                            let selected = selectedCloudIndex == idx
                            let bob = MotionPrefs.reduced ? 0.0 : sin(t * 2.0 + Double(idx) * 1.1) * 4.5
                            Button {
                                withAnimation(.fluidBounce) { selectedCloudIndex = idx }
                            } label: {
                                VStack(spacing: 8) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(p.color.opacity(selected ? 0.24 : 0.12))
                                            .frame(width: 58, height: 58)
                                        Image(systemName: p.symbol)
                                            .font(.title2)
                                            .foregroundStyle(p.color)
                                            .symbolEffect(.bounce, value: selected ? 1 : 0)
                                    }
                                    Text(p.name)
                                        .font(.caption.weight(selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? .primary : .secondary)
                                }
                                .padding(.vertical, 10)
                                .padding(.horizontal, 12)
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(selected ? Color.primary.opacity(0.08) : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(selected ? p.color.opacity(0.55) : Color.clear, lineWidth: 1.5)
                                )
                                .scaleEffect(selected ? 1.06 : 1.0)
                                .offset(y: selected ? -3 : bob)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            VStack(spacing: 6) {
                Text("Your cloud photos, unified like Apple Photos")
                    .font(.title2.weight(.semibold))
                Text(providers[selectedCloudIndex].detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.fluid, value: selectedCloudIndex)
            }

            HStack(spacing: 10) {
                ForEach(Array(highlights.enumerated()), id: \.offset) { idx, h in
                    let active = selectedHighlight == idx
                    Button {
                        withAnimation(.fluid) { selectedHighlight = idx }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: h.symbol)
                                .foregroundStyle(active ? accent.color : .secondary)
                            Text(h.title)
                                .font(.callout.weight(active ? .semibold : .medium))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassSurface(in: Capsule(), interactive: true)
                        .overlay(
                            Capsule().strokeBorder(active ? accent.color.opacity(0.75) : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.pressable)
                }
            }

            Text(highlights[selectedHighlight].text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 540, minHeight: 38)
                .padding(.horizontal, 16)
                .animation(.fluid, value: selectedHighlight)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 28)
    }

    // MARK: - Step 2: Live Source Connection

    private var sourcesStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connect your photos & videos")
                        .font(.title3.weight(.semibold))
                    Text("Click any synced cloud folder on this Mac or add a custom folder. Cloud Gallery never modifies originals unless you edit or trash them.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    withAnimation(.fluid) {
                        detectedFolders = LocalFolderProvider.detectSyncedFolders()
                    }
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if detectedFolders.isEmpty {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.badge.plus")
                                .font(.title2)
                                .foregroundStyle(accent.color)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("No synced OneDrive, Google Drive, or Dropbox folders detected yet")
                                    .font(.callout.weight(.medium))
                                Text("Choose any photo folder on your Mac below to get started immediately.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(14)
                        .glassSurface(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    } else {
                        ForEach(detectedFolders) { folder in
                            let existing = store.accounts.first { $0.rootPath == folder.id }
                            let isAdded = existing != nil
                            HStack(spacing: 12) {
                                Image(systemName: folder.symbol)
                                    .font(.title3)
                                    .frame(width: 30)
                                    .foregroundStyle(isAdded ? .green : accent.color)
                                    .symbolEffect(.bounce, value: isAdded ? 1 : 0)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder.name)
                                        .font(.callout.weight(.semibold))
                                    Text(folder.url.path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer()

                                Button {
                                    withAnimation(.fluidBounce) {
                                        if let existing {
                                            Task { await store.removeSource(existing) }
                                        } else {
                                            store.addDetectedFolder(folder)
                                        }
                                    }
                                } label: {
                                    Label(isAdded ? "Added" : "Add",
                                          systemImage: isAdded ? "checkmark" : "plus")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(isAdded ? .green : accent.color)
                            }
                            .padding(12)
                            .glassSurface(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }

                    let customAccounts = store.accounts.filter { acc in
                        !detectedFolders.contains { $0.id == acc.rootPath }
                    }
                    if !customAccounts.isEmpty {
                        Text("Custom folders")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)

                        ForEach(customAccounts) { account in
                            HStack(spacing: 12) {
                                Image(systemName: account.kind.symbol)
                                    .frame(width: 28)
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(account.displayName).font(.callout.weight(.medium))
                                    if let detail = account.detail {
                                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    Task { await store.removeSource(account) }
                                }
                                .controlSize(.small)
                            }
                            .padding(10)
                            .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            HStack(spacing: 12) {
                Button {
                    chooseLocalFolder()
                } label: {
                    if connectingLocal {
                        MinimalLoader(size: 13, lineWidth: 1.5)
                    } else {
                        Label("Choose Folder on Mac…", systemImage: "folder.badge.plus")
                    }
                }
                .disabled(connectingLocal)

                if detectedFolders.count > 1 {
                    let unadded = detectedFolders.filter { f in !store.accounts.contains { $0.rootPath == f.id } }
                    if !unadded.isEmpty {
                        Button("Add All Detected (\(unadded.count))") {
                            withAnimation(.fluidBounce) {
                                unadded.forEach { store.addDetectedFolder($0) }
                            }
                        }
                    }
                }

                Spacer()

                if let sourceError {
                    Text(sourceError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 18)
    }

    // MARK: - Step 3: Interactive Playground

    private var playgroundStep: some View {
        let samples: [(id: Int, title: String, subtitle: String, symbol: String, colors: [Color], badge: String?)] = [
            (0, "Coastal Sunset", "Live Photo • 4K", "sun.horizon.fill", [.orange, .pink], "livephoto"),
            (1, "Alpine Ridge", "RAW • f/2.8", "mountain.2.fill", [.blue, .indigo], nil),
            (2, "Evening Reel", "0:24 Video", "play.circle.fill", [.purple, .cyan], "play.fill"),
            (3, "Botanical", "Portrait", "leaf.fill", [.green, .teal], nil),
            (4, "City Lights", "Night • HEIC", "sparkles", [.indigo, .pink], "livephoto"),
            (5, "Studio", "12 MP", "camera.aperture", [.teal, .blue], nil)
        ]
        let shortcuts: [(key: String, title: String, detail: String)] = [
            ("Space", "Quick Peek", "Click any tile below to preview Quick Peek right away."),
            ("♥", "Instant Favorites", "Click a heart icon to test spring favorite toggling."),
            ("Zoom", "Live Grid Density", "Drag the thumbnail slider to resize the adaptive grid smoothly."),
            ("⌘R", "Background Sync", "Press ⌘R anytime to refresh all connected cloud sources.")
        ]

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Try how Cloud Gallery feels")
                        .font(.title3.weight(.semibold))
                    Text(shortcuts[demoSelectedShortcut].detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .animation(.fluid, value: demoSelectedShortcut)
                }
                Spacer()
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $demoThumbSize, in: 66...132)
                        .frame(width: 110)
                    Image(systemName: "photo")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }

            ZStack {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: demoThumbSize, maximum: demoThumbSize * 1.4), spacing: 6)],
                        spacing: 6
                    ) {
                        ForEach(samples, id: \.id) { sample in
                            let isFav = demoFavorites.contains(sample.id)
                            let isPeeked = demoPeekIndex == sample.id
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(LinearGradient(colors: sample.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .aspectRatio(1, contentMode: .fit)
                                    .overlay {
                                        Image(systemName: sample.symbol)
                                            .font(.system(size: max(18, demoThumbSize * 0.3)))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .shadow(radius: 4)
                                    }
                                    .overlay(alignment: .topLeading) {
                                        if let badge = sample.badge {
                                            Image(systemName: badge)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .padding(6)
                                        }
                                    }
                                    .overlay(alignment: .bottomTrailing) {
                                        Button {
                                            withAnimation(.fluidBounce) {
                                                if isFav { demoFavorites.remove(sample.id) }
                                                else { demoFavorites.insert(sample.id) }
                                                demoSelectedShortcut = 1
                                            }
                                        } label: {
                                            Image(systemName: isFav ? "heart.fill" : "heart")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(isFav ? .red : .white.opacity(0.85))
                                                .padding(6)
                                                .symbolEffect(.bounce, value: isFav)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(isPeeked ? accent.color : Color.clear, lineWidth: 2.5)
                                    )
                            }
                            .scaleEffect(isPeeked ? 0.96 : 1)
                            .onTapGesture {
                                withAnimation(.fluidBounce) {
                                    demoPeekIndex = (demoPeekIndex == sample.id) ? nil : sample.id
                                    demoSelectedShortcut = 0
                                }
                            }
                        }
                    }
                    .padding(10)
                    .animation(.fluid, value: demoThumbSize)
                }
                .frame(height: 224)
                .glassSurface(in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                if let idx = demoPeekIndex, let sample = samples.first(where: { $0.id == idx }) {
                    HStack(spacing: 14) {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(LinearGradient(colors: sample.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 72, height: 72)
                            .overlay {
                                Image(systemName: sample.symbol)
                                    .font(.title2)
                                    .foregroundStyle(.white)
                            }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(sample.title).font(.headline)
                            Text(sample.subtitle).font(.caption).foregroundStyle(.secondary)
                            Text("Tap card again to dismiss Quick Peek")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button {
                            withAnimation(.fluid) { demoPeekIndex = nil }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .frame(width: 340)
                    .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(accent.color.opacity(0.55), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.28), radius: 20, y: 8)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                }
            }

            HStack(spacing: 8) {
                ForEach(Array(shortcuts.enumerated()), id: \.offset) { idx, sc in
                    let active = demoSelectedShortcut == idx
                    Button {
                        withAnimation(.fluid) { demoSelectedShortcut = idx }
                    } label: {
                        HStack(spacing: 6) {
                            Text(sc.key)
                                .font(.caption2.monospaced().weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(accent.color.opacity(active ? 0.25 : 0.12), in: RoundedRectangle(cornerRadius: 5))
                            Text(sc.title)
                                .font(.caption.weight(active ? .semibold : .medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .glassSurface(in: Capsule(), interactive: true)
                        .overlay(
                            Capsule().strokeBorder(active ? accent.color.opacity(0.7) : Color.clear, lineWidth: 1.2)
                        )
                    }
                    .buttonStyle(.pressable)
                }
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 18)
    }

    // MARK: - Step 4: Live Personalization

    private var personalizeStep: some View {
        let previewColors: [Color] = [.blue, .teal, .orange, .pink, .purple, .green]
        return HStack(spacing: 22) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Make it yours")
                    .font(.title3.weight(.semibold))
                Text("Changes apply live to your real Cloud Gallery preferences.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Grid corners")
                                .font(.callout.weight(.medium))
                            Spacer()
                            Picker("", selection: $gridCornerRadius) {
                                Text("Sharp").tag(0.0)
                                Text("Soft").tag(6.0)
                                Text("Rounded").tag(12.0)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 190)
                        }
                    }

                    HStack {
                        Text("Grid spacing")
                            .font(.callout.weight(.medium))
                        Spacer()
                        Slider(value: $gridSpacing, in: 0...10, step: 1)
                            .frame(width: 170)
                    }

                    Divider().opacity(0.3)

                    Toggle("Tint Liquid Glass with macOS accent (\(accent.label))", isOn: $glassTint)
                        .font(.callout)

                    Toggle("Group people automatically (on-device)", isOn: $scanFaces)
                        .font(.callout)

                    Toggle("Slowly scan online videos in the cloud for faces", isOn: $scanOnlineVideosSlowly)
                        .font(.callout)
                        .disabled(!scanFaces)
                        .padding(.leading, 18)

                    Toggle("Only scan online videos while charging", isOn: $scanOnlineVideosOnlyOnCharging)
                        .font(.callout)
                        .disabled(!scanFaces)
                        .padding(.leading, 36)

                    Toggle("Ask before installing app updates", isOn: Binding(
                        get: { updater.askBeforeUpdating },
                        set: { updater.askBeforeUpdating = $0 }
                    ))
                    .font(.callout)
                }
                .padding(16)
                .glassSurface(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 14) {
                Text("Live Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: gridSpacing), count: 3),
                    spacing: gridSpacing
                ) {
                    ForEach(Array(previewColors.enumerated()), id: \.offset) { _, c in
                        RoundedRectangle(cornerRadius: gridCornerRadius, style: .continuous)
                            .fill(LinearGradient(colors: [c, c.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
                .padding(12)
                .frame(width: 210)
                .glassSurface(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .animation(.fluid, value: gridSpacing)
                .animation(.fluid, value: gridCornerRadius)

                HStack(spacing: 14) {
                    Image(systemName: "heart.fill")
                    Image(systemName: "square.and.arrow.up")
                    Image(systemName: "sparkles")
                }
                .font(.callout)
                .padding(.horizontal, 18)
                .frame(height: 38)
                .glassSurface(in: Capsule(), interactive: true)
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 18)
    }

    // MARK: - Actions

    private func goTo(_ next: Int) {
        let clamped = min(max(next, 0), steps.count - 1)
        guard clamped != step else { return }
        direction = clamped > step ? 1 : -1
        withAnimation(.fluid) {
            step = clamped
        }
    }

    private func chooseLocalFolder() {
        sourceError = nil
        connectingLocal = true
        Task {
            do {
                try await store.addSource(.local)
            } catch GalleryError.cancelled {
                // user cancelled
            } catch {
                sourceError = error.localizedDescription
            }
            connectingLocal = false
        }
    }

    private func finish(startSync: Bool) {
        hasCompletedOnboarding = true
        withAnimation(.fluid) {
            store.showOnboarding = false
        }
        if startSync && !store.accounts.isEmpty && !store.isSyncing {
            store.syncAll()
        }
    }
}
