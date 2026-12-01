import AppKit
import SwiftUI

// MARK: - Cached Face Crop Image

private final class FaceCropCache: @unchecked Sendable {
    static let shared = FaceCropCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 1200
        return c
    }()

    func image(for key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
}

/// Cropped face preview from an item's thumbnail using normalized Vision coordinates (bottom-left origin).
/// Uses an in-memory crop cache and off-main CGImage cropping so grids scroll cleanly at full frame rate.
struct FaceCropImage: View {
    let itemID: String
    let faceRect: CGRect
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    private var cacheKey: String {
        "\(itemID)|\(Int((faceRect.origin.x * 1000).rounded()))|\(Int((faceRect.origin.y * 1000).rounded()))|\(Int((faceRect.width * 1000).rounded()))"
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image = image ?? FaceCropCache.shared.image(for: cacheKey) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: cacheKey) {
            await load()
        }
    }

    private func load() async {
        let key = cacheKey
        if let hit = FaceCropCache.shared.image(for: key) {
            if image !== hit { image = hit }
            return
        }
        guard let item = store.item(withID: itemID) else { return }
        let account = store.account(for: item)
        guard let ns = await ThumbnailService.shared.image(for: item, account: account) else { return }
        if Task.isCancelled { return }
        let rect = faceRect
        let cropped: NSImage? = await Task.detached(priority: .userInitiated) {
            guard let cg = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let w = CGFloat(cg.width), h = CGFloat(cg.height)
            let crop = CGRect(
                x: rect.minX * w,
                y: (1 - rect.maxY) * h,
                width: rect.width * w,
                height: rect.height * h
            ).integral
            guard crop.width >= 2, crop.height >= 2, let face = cg.cropping(to: crop) else { return nil }
            return NSImage(cgImage: face, size: NSSize(width: face.width, height: face.height))
        }.value
        if let cropped, !Task.isCancelled {
            FaceCropCache.shared.store(cropped, for: key)
            image = cropped
        }
    }
}

/// Photo preview with optional face highlight box and smooth full-resolution upgrade + zoom support.
private struct ContextPhotoThumbnail: View {
    let itemID: String
    let highlightRect: CGRect?
    var preferHighRes: Bool = false
    var zoomedToHighlight: Bool = false
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Rectangle().fill(.black.opacity(0.86))
                if let image {
                    let imgSize = image.size
                    let scale = (imgSize.width > 0 && imgSize.height > 0)
                        ? min(geo.size.width / imgSize.width, geo.size.height / imgSize.height)
                        : 1
                    let fittedW = max(1, imgSize.width * scale)
                    let fittedH = max(1, imgSize.height * scale)
                    let anchorX = max(0.15, min(0.85, highlightRect?.midX ?? 0.5))
                    let anchorY = max(0.15, min(0.85, 1.0 - (highlightRect?.midY ?? 0.5)))

                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .overlay {
                            if let r = highlightRect {
                                GeometryReader { imgGeo in
                                    let box = CGRect(
                                        x: r.minX * imgGeo.size.width,
                                        y: (1 - r.maxY) * imgGeo.size.height,
                                        width: r.width * imgGeo.size.width,
                                        height: r.height * imgGeo.size.height
                                    )
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Color.yellow, lineWidth: zoomedToHighlight ? 1.5 : 2.2)
                                        .shadow(color: .black.opacity(0.65), radius: 2.5)
                                        .frame(width: max(12, box.width), height: max(12, box.height))
                                        .position(x: box.midX, y: box.midY)
                                }
                            }
                        }
                        .frame(width: fittedW, height: fittedH)
                        .scaleEffect(zoomedToHighlight ? 2.1 : 1.0, anchor: UnitPoint(x: anchorX, y: anchorY))
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    MinimalLoader(size: 20, color: .white.opacity(0.75))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: "\(itemID)|\(preferHighRes)") {
            guard let item = store.item(withID: itemID) else { return }
            let account = store.account(for: item)
            if image == nil {
                image = await ThumbnailService.shared.image(for: item, account: account)
            }
            if preferHighRes, item.kind == .photo, let account,
               let full = try? await MediaLoader.shared.image(for: item, account: account, maxPixel: 1800),
               !Task.isCancelled {
                image = full
            }
        }
    }
}

// MARK: - Sidebar Avatar & Row

/// Round face thumbnail cropped from the person's best photo.
struct PersonAvatar: View {
    let person: Person
    var size: CGFloat = 26

    var body: some View {
        FaceCropImage(itemID: person.repItemID, faceRect: person.repRect)
            .frame(width: size, height: size)
            .clipShape(Circle())
    }
}

struct PersonRow: View {
    let person: Person
    @Environment(LibraryStore.self) private var store

    var body: some View {
        HStack(spacing: 6) {
            Label {
                Text(store.displayName(person)).lineLimit(1)
            } icon: {
                PersonAvatar(person: person)
            }
            Spacer(minLength: 4)
            if person.doubtCount > 0 {
                Button {
                    store.selection = .person(person.id)
                    store.openCalibration(for: person, startAtDoubts: true)
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "questionmark.circle.fill")
                        Text("\(person.doubtCount)")
                    }
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("\(person.doubtCount) uncertain photo\(person.doubtCount == 1 ? "" : "s") — click to review")
            }
        }
        .badge(person.itemIDs.count)
        .contextMenu {
            Button(person.doubtCount > 0
                   ? "Calibrate & Review (\(person.doubtCount) in doubt)…"
                   : "Calibrate \(store.displayName(person))…") {
                store.openCalibration(for: person, startAtDoubts: person.doubtCount > 0)
            }
            Button("Rename…") { store.promptRename(person) }
            let others = store.people.filter { $0.id != person.id }
            if !others.isEmpty {
                Menu("Merge Into") {
                    ForEach(others.prefix(15)) { other in
                        Button(store.displayName(other)) { Task { await store.mergePerson(person, into: other) } }
                    }
                }
            }
            if person.calibration.isCalibrated {
                Divider()
                Button("Reset Calibration") {
                    Task { await store.resetCalibration(for: person.id) }
                }
            }
            Divider()
            Button("Hide Person", systemImage: "eye.slash") {
                Task { await store.hidePerson(person) }
            }
        }
        .transition(.opacity.combined(with: .move(edge: .leading)))
    }
}

// MARK: - Top Banner Inside a Person's Grid

struct PersonHeaderBanner: View {
    let person: Person
    @Environment(LibraryStore.self) private var store

    private var name: String { store.displayName(person) }
    private var confirmedCount: Int { person.members.filter(\.isConfirmed).count }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                PersonAvatar(person: person, size: 52)
                    .overlay(Circle().stroke(Color.primary.opacity(0.12), lineWidth: 1))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(name)
                            .font(.title3.weight(.semibold))
                        if person.calibration.isCalibrated {
                            Label("Calibrated", systemImage: "checkmark.seal.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14), in: Capsule())
                        } else {
                            Text("Uncalibrated")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                    }

                    Text("\(person.itemIDs.count) photos • \(confirmedCount) confirmed • \(person.calibration.referenceFaceIDs.count) reference anchors")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let summary = person.modelSummary {
                        Label(summary, systemImage: "sparkles")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                HStack(spacing: 8) {
                    Button("Rename…") { store.promptRename(person) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                    Button {
                        store.openCalibration(for: person, startAtDoubts: false)
                    } label: {
                        Label("Calibrate…", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        Task { await store.hidePerson(person) }
                    } label: {
                        Image(systemName: "eye.slash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Hide Person from People")
                }
            }

            if person.doubtCount > 0 {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.title3)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Not sure about \(person.doubtCount) \(person.doubtCount == 1 ? "photo" : "photos") — is this \(name)?")
                            .font(.callout.weight(.medium))
                        Text("Confirming or rejecting borderline matches teaches Cloud Gallery to recognize \(name) accurately.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        store.openCalibration(for: person, startAtDoubts: true)
                    } label: {
                        Label("Review Doubtful Faces (\(person.doubtCount))", systemImage: "questionmark.circle")
                    }
                    .prominentGlassButton()
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.orange.opacity(0.30), lineWidth: 1)
                )
            }
        }
        .padding(14)
        .glassSurface(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }
}

// MARK: - Guided Person Calibration Sheet

struct PersonCalibrationSheet: View {
    let personID: String
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    enum Tab: String, CaseIterable, Identifiable {
        case doubts, references, sensitivity
        var id: String { rawValue }
    }

    enum MemberFilter: String, CaseIterable, Identifiable {
        case all, anchors, confirmed, auto
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "All"
            case .anchors: "Anchors"
            case .confirmed: "Confirmed"
            case .auto: "Auto-Matched"
            }
        }
    }

    private struct CalibrationUndoEntry {
        let person: Person
        let calibration: PersonCalibration
    }

    @State private var tab: Tab = .doubts
    @State private var memberFilter: MemberFilter = .all
    @State private var nameDraft = ""
    @State private var sensitivity = 0.45
    @State private var includeSideProfiles = true
    @State private var previewCounts: (matched: Int, doubt: Int)?
    @State private var isInlineFullPhoto = false
    @State private var inlineShowBox = true
    @State private var inlineZoomed = false
    @State private var showLibraryPicker = false
    @State private var showNewPersonAlert = false
    @State private var newPersonName = ""
    @State private var pendingNewPersonFaceID: String?
    @State private var inspectedFace: InspectedFaceContext?
    @State private var undoStack: [CalibrationUndoEntry] = []
    @State private var previewTask: Task<Void, Never>?
    @State private var accent = SystemAccent.shared
    @FocusState private var nameFieldFocused: Bool

    private var person: Person? { store.person(withID: personID) }
    private var displayName: String { person.map { store.displayName($0) } ?? "Person" }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if let person {
                    header(person)
                    Divider()
                    tabBar(person)
                    Divider()

                    Group {
                        switch tab {
                        case .doubts:
                            doubtsView(person)
                        case .references:
                            referencesView(person)
                        case .sensitivity:
                            sensitivityView(person)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Divider()
                    footer(person)
                } else {
                    ContentUnavailableView("Person not available", systemImage: "person.slash")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    HStack {
                        Spacer()
                        Button("Close") { dismiss() }
                    }
                    .padding(14)
                }
            }
            .blur(radius: (inspectedFace != nil || showLibraryPicker) ? 1.5 : 0)

            if showLibraryPicker {
                LibraryFacePickerOverlay(
                    personID: personID,
                    personName: displayName,
                    onInspectFull: { ctx in
                        withAnimation(.easeOut(duration: 0.16)) { inspectedFace = ctx }
                    },
                    onClose: {
                        withAnimation(.easeOut(duration: 0.16)) { showLibraryPicker = false }
                    }
                )
                .environment(store)
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .zIndex(10)
            }

            if let ctx = inspectedFace {
                FullPhotoLightboxOverlay(
                    personID: personID,
                    personName: displayName,
                    context: ctx,
                    onClose: {
                        withAnimation(.easeOut(duration: 0.16)) { inspectedFace = nil }
                    },
                    onPickedFromLibrary: {
                        withAnimation(.easeOut(duration: 0.16)) {
                            inspectedFace = nil
                            showLibraryPicker = false
                        }
                    }
                )
                .environment(store)
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
                .zIndex(20)
            }
        }
        .frame(width: 840, height: 650)
        .onAppear { syncFromPerson() }
        .onChange(of: personID) {
            undoStack.removeAll()
            inspectedFace = nil
            showLibraryPicker = false
            syncFromPerson()
        }
        .onChange(of: tab) {
            if tab == .sensitivity { refreshPreview() }
        }
        .onChange(of: person?.calibration) {
            if tab == .sensitivity { refreshPreview() }
        }
        .onKeyPress(.escape) {
            if inspectedFace != nil {
                withAnimation(.easeOut(duration: 0.16)) { inspectedFace = nil }
                return .handled
            }
            if showLibraryPicker {
                withAnimation(.easeOut(duration: 0.16)) { showLibraryPicker = false }
                return .handled
            }
            saveName()
            dismiss()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "yYnNfFzZ")) { key in
            guard !nameFieldFocused, inspectedFace == nil, !showLibraryPicker, !showNewPersonAlert else {
                return .ignored
            }
            let ch = key.characters.lowercased()
            if ch == "z" && key.modifiers.contains(.command) {
                if !undoStack.isEmpty {
                    performUndo()
                    return .handled
                }
                return .ignored
            }
            guard tab == .doubts, let p = person, let doubt = p.doubts.first else {
                return .ignored
            }
            switch ch {
            case "y":
                performConfirm(doubt, for: p)
                return .handled
            case "n":
                performReject(doubt, for: p)
                return .handled
            case "f":
                withAnimation(.easeInOut(duration: 0.18)) {
                    isInlineFullPhoto.toggle()
                    if !isInlineFullPhoto { inlineZoomed = false }
                }
                return .handled
            default:
                return .ignored
            }
        }
        .onKeyPress(.return) {
            guard !nameFieldFocused, inspectedFace == nil, !showLibraryPicker, !showNewPersonAlert,
                  tab == .doubts, let p = person, let doubt = p.doubts.first else {
                return .ignored
            }
            performConfirm(doubt, for: p)
            return .handled
        }
        .onKeyPress(.space) {
            guard !nameFieldFocused, inspectedFace == nil, !showLibraryPicker, !showNewPersonAlert,
                  tab == .doubts, let p = person, let doubt = p.doubts.first else {
                return .ignored
            }
            performSkip(doubt, for: p)
            return .handled
        }
        .alert("New Person Name", isPresented: $showNewPersonAlert) {
            TextField("Name", text: $newPersonName)
            Button("Cancel", role: .cancel) { pendingNewPersonFaceID = nil }
            Button("Create") {
                if let fid = pendingNewPersonFaceID {
                    let targetName = newPersonName
                    pendingNewPersonFaceID = nil
                    Task { await store.createPerson(named: targetName, fromFace: fid, removingFrom: personID) }
                }
            }
        } message: {
            Text("Create a separate person using this face.")
        }
    }

    private func syncFromPerson() {
        guard let p = person else { return }
        nameDraft = p.name ?? ""
        sensitivity = p.calibration.sensitivity
        includeSideProfiles = p.calibration.includeSideProfiles
        if store.calibrationStartAtDoubts && !p.doubts.isEmpty {
            tab = .doubts
        } else if p.doubts.isEmpty {
            tab = .references
        } else {
            tab = .doubts
        }
        refreshPreview()
    }

    // MARK: Actions + Undo

    private func pushUndo(_ p: Person) {
        undoStack.append(CalibrationUndoEntry(person: p, calibration: p.calibration))
        if undoStack.count > 25 { undoStack.removeFirst() }
    }

    private func performConfirm(_ doubt: DoubtMatch, for p: Person) {
        pushUndo(p)
        inlineZoomed = false
        Task { await store.confirmFace(doubt.faceID, for: p.id) }
    }

    private func performReject(_ doubt: DoubtMatch, for p: Person) {
        pushUndo(p)
        inlineZoomed = false
        Task { await store.rejectFace(doubt.faceID, from: p.id) }
    }

    private func performSkip(_ doubt: DoubtMatch, for p: Person) {
        pushUndo(p)
        inlineZoomed = false
        Task { await store.skipDoubt(doubt.faceID, for: p.id) }
    }

    private func performUndo() {
        guard let previous = undoStack.popLast() else { return }
        inlineZoomed = false
        store.optimisticallyRestorePerson(previous.person)
        sensitivity = previous.calibration.sensitivity
        includeSideProfiles = previous.calibration.includeSideProfiles
        Task { await store.undoCalibrationStep(for: personID, snapshot: previous.calibration) }
    }

    // MARK: Header & Modern Pill Tabs

    private func header(_ person: Person) -> some View {
        HStack(spacing: 14) {
            PersonAvatar(person: person, size: 50)
                .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 1))

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    TextField("Person Name", text: $nameDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.headline)
                        .frame(maxWidth: 230)
                        .focused($nameFieldFocused)
                        .onSubmit {
                            saveName()
                            nameFieldFocused = false
                        }

                    if nameDraft.trimmingCharacters(in: .whitespaces) != (person.name ?? "") &&
                        !nameDraft.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button("Save Name") {
                            saveName()
                            nameFieldFocused = false
                        }
                        .controlSize(.small)
                    }

                    if let acceptT = person.effectiveAcceptThreshold {
                        let gatePct = Int(((1.0 - acceptT) * 100).rounded())
                        Label("Gate \(gatePct)%", systemImage: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(accent.color)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(accent.color.opacity(0.12), in: Capsule())
                    }
                }

                HStack(spacing: 8) {
                    Text("\(person.itemIDs.count) photos")
                    Text("•").foregroundStyle(.tertiary)
                    Text("\(person.calibration.confirmedFaceIDs.count) confirmed")
                    Text("•").foregroundStyle(.tertiary)
                    Text("\(person.calibration.referenceFaceIDs.count)/8 anchors")
                    Text("•").foregroundStyle(.tertiary)
                    if person.doubtCount > 0 {
                        Text("\(person.doubtCount) to review")
                            .foregroundStyle(.orange)
                    } else {
                        Text("All clear")
                            .foregroundStyle(.green)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                saveName()
                dismiss()
                Task { await store.hidePerson(person) }
            } label: {
                Label("Hide", systemImage: "eye.slash")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help("Hide \(displayName) from People (restore anytime in Settings)")

            Button("Done") {
                saveName()
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func tabBar(_ person: Person) -> some View {
        HStack(spacing: 8) {
            tabPill(
                .doubts,
                title: "Review Doubts",
                symbol: "questionmark.circle.fill",
                badge: person.doubtCount > 0 ? "\(person.doubtCount)" : nil,
                badgeColor: .orange
            )
            tabPill(
                .references,
                title: "Photos & Anchors",
                symbol: "photo.stack.fill",
                badge: "\(person.calibration.referenceFaceIDs.count)/8",
                badgeColor: .secondary
            )
            tabPill(
                .sensitivity,
                title: "Sensitivity & Model",
                symbol: "slider.horizontal.3",
                badge: nil,
                badgeColor: .secondary
            )
            Spacer()

            if !undoStack.isEmpty {
                Button {
                    performUndo()
                } label: {
                    Label(undoStack.count > 1 ? "Undo (\(undoStack.count))" : "Undo",
                          systemImage: "arrow.uturn.backward")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut("z", modifiers: .command)
                .help("Undo last calibration change (⌘Z)")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func tabPill(_ target: Tab, title: String, symbol: String, badge: String?, badgeColor: Color) -> some View {
        let selected = tab == target
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) { tab = target }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.callout.weight(selected ? .semibold : .medium))
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            selected ? Color.white.opacity(0.22) : badgeColor.opacity(0.16),
                            in: Capsule()
                        )
                        .foregroundStyle(selected ? .white : badgeColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                selected ? AnyShapeStyle(accent.color) : AnyShapeStyle(Color.primary.opacity(0.06)),
                in: Capsule()
            )
            .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: Tab 1 — Fast, Keyboard-Driven Doubt Review + Inline Full Photo

    @ViewBuilder
    private func doubtsView(_ person: Person) -> some View {
        if let doubt = person.doubts.first {
            let item = store.item(withID: doubt.itemID)
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Label("Is this \(displayName)?", systemImage: "person.crop.circle.badge.questionmark")
                        .font(.title3.weight(.semibold))

                    Spacer()

                    if let item {
                        Menu {
                            Button("Ignore Folder “\(store.folderDisplayName(for: item))”", systemImage: "folder.badge.minus") {
                                store.ignoreFolder(for: item)
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.callout)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Photo folder options")
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isInlineFullPhoto.toggle()
                            if !isInlineFullPhoto { inlineZoomed = false }
                        }
                    } label: {
                        Label(
                            isInlineFullPhoto ? "Split View" : "Full Image",
                            systemImage: isInlineFullPhoto ? "rectangle.split.2x1" : "arrow.up.left.and.arrow.down.right"
                        )
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Toggle full photo view (F)")

                    Text("\(person.doubts.count) left")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .foregroundStyle(.orange)
                }

                // Visual Stage: either Split (Crop + Context) or Inline Full Image
                Group {
                    if isInlineFullPhoto {
                        ZStack(alignment: .topTrailing) {
                            ContextPhotoThumbnail(
                                itemID: doubt.itemID,
                                highlightRect: inlineShowBox ? doubt.faceRect : nil,
                                preferHighRes: true,
                                zoomedToHighlight: inlineZoomed
                            )
                            .frame(maxWidth: .infinity, maxHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                withAnimation(.fluid) { inlineZoomed.toggle() }
                            }

                            HStack(spacing: 6) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.14)) { inlineShowBox.toggle() }
                                } label: {
                                    Label(inlineShowBox ? "Hide Box" : "Show Face",
                                          systemImage: inlineShowBox ? "viewfinder.circle.fill" : "viewfinder.circle")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(.black.opacity(0.65), in: Capsule())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.fluid) { inlineZoomed.toggle() }
                                } label: {
                                    Label(inlineZoomed ? "Fit" : "2× Zoom",
                                          systemImage: inlineZoomed ? "arrow.down.right.and.arrow.up.left" : "plus.magnifyingglass")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(.black.opacity(0.65), in: Capsule())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        inspectedFace = InspectedFaceContext(
                                            faceID: doubt.faceID,
                                            itemID: doubt.itemID,
                                            faceRect: doubt.faceRect,
                                            title: item?.name ?? "Photo",
                                            subtitle: "\(Int((doubt.confidence * 100).rounded()))% match — \(doubt.reason)",
                                            mode: .doubt(doubt)
                                        )
                                    }
                                } label: {
                                    Image(systemName: "arrow.up.forward.square")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(6)
                                        .background(.black.opacity(0.65), in: Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Open Lightbox with All People")
                            }
                            .padding(10)
                        }
                    } else {
                        HStack(spacing: 16) {
                            VStack(spacing: 6) {
                                FaceCropImage(itemID: doubt.itemID, faceRect: doubt.faceRect)
                                    .frame(width: 220, height: 220)
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                                    )
                                Text("Detected Face")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            VStack(spacing: 6) {
                                ZStack(alignment: .bottomTrailing) {
                                    ContextPhotoThumbnail(itemID: doubt.itemID, highlightRect: doubt.faceRect, preferHighRes: true)
                                        .frame(maxWidth: .infinity, maxHeight: 220)
                                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                                        )

                                    Label("Full Image", systemImage: "arrow.up.left.and.arrow.down.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(.black.opacity(0.68), in: Capsule())
                                        .padding(10)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        inspectedFace = InspectedFaceContext(
                                            faceID: doubt.faceID,
                                            itemID: doubt.itemID,
                                            faceRect: doubt.faceRect,
                                            title: item?.name ?? "Photo",
                                            subtitle: "\(Int((doubt.confidence * 100).rounded()))% match — \(doubt.reason)",
                                            mode: .doubt(doubt)
                                        )
                                    }
                                }
                                .help("Click to view full image & all detected people")

                                HStack {
                                    Text(item?.name ?? "Photo")
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if let date = item?.date {
                                        Text("• \(date.formatted(date: .abbreviated, time: .omitted))")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .id(doubt.faceID)
                .transition(.opacity)

                // Confidence & reason pill bar
                HStack(spacing: 12) {
                    ProgressView(value: doubt.confidence)
                        .frame(width: 100)
                        .tint(doubt.confidence >= 0.70 ? .green : .orange)
                    Text("\(Int((doubt.confidence * 100).rounded()))% match")
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                    Text("— \(doubt.reason)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(doubt.isCurrentlyInGroup ? "Currently in \(displayName)" : "Suggested addition")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                // Modern keyboard-accelerated action bar
                HStack(spacing: 10) {
                    Button(role: .destructive) {
                        performReject(doubt, for: person)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "xmark")
                            Text("Not \(displayName)")
                            keycap("N")
                        }
                        .frame(minWidth: 132)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Menu {
                        let others = store.people.filter { $0.id != person.id }
                        if !others.isEmpty {
                            ForEach(others.prefix(20)) { other in
                                Button(store.displayName(other)) {
                                    pushUndo(person)
                                    Task { await store.reassignFace(doubt.faceID, from: person.id, to: other.id) }
                                }
                            }
                            Divider()
                        }
                        Button("New Person…") {
                            newPersonName = ""
                            pendingNewPersonFaceID = doubt.faceID
                            showNewPersonAlert = true
                        }
                    } label: {
                        Label("Someone Else", systemImage: "person.2")
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.large)

                    Button {
                        performSkip(doubt, for: person)
                    } label: {
                        HStack(spacing: 6) {
                            Text("Skip")
                            keycap("Space")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Spacer()

                    Button {
                        performConfirm(doubt, for: person)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark")
                            Text("Yes, It's \(displayName)")
                            keycap("Y")
                        }
                        .frame(minWidth: 165)
                    }
                    .prominentGlassButton()
                    .controlSize(.large)
                }
            }
            .padding(20)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.green)
                Text("All doubtful matches reviewed for \(displayName)")
                    .font(.title3.weight(.semibold))
                Text("Every detected face for \(displayName) is currently clear. You can inspect Photos & Anchors or fine-tune Sensitivity.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) {
                    if !undoStack.isEmpty {
                        Button {
                            performUndo()
                        } label: {
                            Label("Undo Last", systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("Photos & Anchors") { withAnimation(.easeInOut(duration: 0.15)) { tab = .references } }
                        .buttonStyle(.bordered)
                    Button("Sensitivity & Model") { withAnimation(.easeInOut(duration: 0.15)) { tab = .sensitivity } }
                        .buttonStyle(.bordered)
                }
            }
            .padding(32)
        }
    }

    private func keycap(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    // MARK: Tab 2 — Filterable Photos & Reference Anchors

    private func filteredMembers(_ person: Person) -> [PersonFaceMember] {
        switch memberFilter {
        case .all: person.members
        case .anchors: person.members.filter(\.isReference)
        case .confirmed: person.members.filter(\.isConfirmed)
        case .auto: person.members.filter { !$0.isConfirmed && !$0.isReference }
        }
    }

    private func referencesView(_ person: Person) -> some View {
        let visible = filteredMembers(person)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    ForEach(MemberFilter.allCases) { f in
                        let active = memberFilter == f
                        Button {
                            withAnimation(.easeInOut(duration: 0.14)) { memberFilter = f }
                        } label: {
                            Text(f.title)
                                .font(.caption.weight(active ? .semibold : .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    active ? AnyShapeStyle(accent.color.opacity(0.18)) : AnyShapeStyle(Color.primary.opacity(0.06)),
                                    in: Capsule()
                                )
                                .foregroundStyle(active ? accent.color : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                Text("\(visible.count) shown")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Button {
                    withAnimation(.easeOut(duration: 0.16)) { showLibraryPicker = true }
                } label: {
                    Label("Add Photo…", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)

            if visible.isEmpty {
                ContentUnavailableView(
                    "No \(memberFilter.title.lowercased()) photos",
                    systemImage: "person.crop.rectangle",
                    description: Text("Switch filter or star clear, varied faces to build reference anchors.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 132), spacing: 12)], spacing: 12) {
                        ForEach(visible) { member in
                            MemberFaceTile(
                                member: member,
                                displayName: displayName,
                                onToggleStar: {
                                    pushUndo(person)
                                    Task { await store.toggleReferenceFace(member.faceID, for: person.id) }
                                },
                                onReject: {
                                    pushUndo(person)
                                    Task { await store.rejectFace(member.faceID, from: person.id) }
                                },
                                onInspectFull: {
                                    let item = store.item(withID: member.itemID)
                                    withAnimation(.easeOut(duration: 0.16)) {
                                        inspectedFace = InspectedFaceContext(
                                            faceID: member.faceID,
                                            itemID: member.itemID,
                                            faceRect: member.faceRect,
                                            title: item?.name ?? "Photo",
                                            subtitle: member.isReference ? "Reference Anchor" : (member.isConfirmed ? "Confirmed Match" : "Auto-Matched"),
                                            mode: .member(member)
                                        )
                                    }
                                },
                                onOpenInViewer: {
                                    if let item = store.item(withID: member.itemID) {
                                        dismiss()
                                        store.openViewer(item, showInfo: true)
                                    }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    // MARK: Tab 3 — Per-Person Sensitivity & Model Insights

    private func sensitivityView(_ person: Person) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Match Strictness for \(displayName)")
                        .font(.headline)

                    Slider(value: $sensitivity, in: 0...1, step: 0.05)
                        .onChange(of: sensitivity) { refreshPreview() }

                    HStack {
                        Text("Strict — Fewer false matches")
                        Spacer()
                        Text("Balanced").fontWeight(.medium)
                        Spacer()
                        Text("Broad — More angles & ages")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let previewCounts {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(accent.color)
                            Text("Live preview: **\(previewCounts.matched)** matched photos • **\(previewCounts.doubt)** uncertain to review")
                                .font(.callout)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(accent.color.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }

                    Toggle("Include side-profile and lower-detail faces automatically", isOn: $includeSideProfiles)
                        .onChange(of: includeSideProfiles) { refreshPreview() }
                }
                .padding(16)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Learned Identity Model", systemImage: "wand.and.stars")
                            .font(.headline)
                        Spacer()
                        if let acceptT = person.effectiveAcceptThreshold {
                            let pct = Int(((1.0 - acceptT) * 100).rounded())
                            Text("Adaptive Gate: \(pct)%")
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.14), in: Capsule())
                                .foregroundStyle(.green)
                        }
                    }

                    HStack(spacing: 10) {
                        statTile("Confirmed", "\(person.calibration.confirmedFaceIDs.count)", .green)
                        statTile("Rejected", "\(person.calibration.rejectedFaceIDs.count)", .orange)
                        statTile("Anchors", "\(person.calibration.referenceFaceIDs.count)/8", .yellow)
                        statTile("Max Prototypes", "\(min(16, max(1, person.calibration.confirmedFaceIDs.count)))", accent.color)
                    }

                    Text("Every confirmation, rejection, and reference star refines the discriminative face center, preserves diverse poses (up to 16 prototypes), tunes the match boundary, and updates the shared Fisher recognition metric.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                HStack {
                    Button("Apply Calibration & Re-Match") {
                        Task {
                            await store.updateCalibration(
                                for: person.id,
                                sensitivity: sensitivity,
                                includeSideProfiles: includeSideProfiles
                            )
                        }
                    }
                    .prominentGlassButton()

                    Spacer()

                    if person.calibration.isCalibrated {
                        Button("Reset Calibration", role: .destructive) {
                            Task {
                                await store.resetCalibration(for: person.id)
                                syncFromPerson()
                            }
                        }
                    }
                }
            }
            .padding(18)
        }
    }

    private func statTile(_ label: String, _ value: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(tint == .yellow ? .primary : tint)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func footer(_ person: Person) -> some View {
        HStack {
            Text("Tip: Press Y (Yes), N (Not), Space (Skip), or F (Full Photo) while reviewing doubts.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if tab == .sensitivity {
                Button("Save & Apply") {
                    saveName()
                    Task {
                        await store.updateCalibration(
                            for: person.id,
                            sensitivity: sensitivity,
                            includeSideProfiles: includeSideProfiles
                        )
                        dismiss()
                    }
                }
                .prominentGlassButton()
            } else {
                Button("Close") {
                    saveName()
                    dismiss()
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func saveName() {
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != (person?.name ?? "") else { return }
        Task { await store.renamePerson(personID, to: trimmed) }
    }

    private func refreshPreview() {
        previewTask?.cancel()
        let sens = sensitivity
        let side = includeSideProfiles
        let allIDs = store.allPhotoIDs
        if let p = person,
           p.calibration.sensitivity == sens,
           p.calibration.includeSideProfiles == side {
            previewCounts = (matched: p.itemIDs.count, doubt: p.doubtCount)
        }
        previewTask = Task {
            let counts = await InsightsEngine.shared.previewCalibration(
                personID: personID,
                sensitivity: sens,
                includeSideProfiles: side,
                existingItemIDs: allIDs
            )
            if !Task.isCancelled {
                previewCounts = (matched: counts.matchedCount, doubt: counts.doubtCount)
            }
        }
    }
}

// MARK: - Lightweight Hover Tile for Photos & Anchors

private struct MemberFaceTile: View {
    let member: PersonFaceMember
    let displayName: String
    let onToggleStar: () -> Void
    let onReject: () -> Void
    let onInspectFull: () -> Void
    let onOpenInViewer: () -> Void

    @State private var hovering = false

    var body: some View {
        ZStack {
            FaceCropImage(itemID: member.itemID, faceRect: member.faceRect)
                .frame(width: 112, height: 112)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            member.isReference ? Color.yellow : (member.isConfirmed ? Color.green : Color.primary.opacity(0.12)),
                            lineWidth: (member.isReference || member.isConfirmed) ? 2.2 : 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture { onInspectFull() }

            if hovering || member.isReference {
                VStack {
                    HStack {
                        if hovering || member.isReference {
                            Button(action: onToggleStar) {
                                Image(systemName: member.isReference ? "star.fill" : "star")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(member.isReference ? .yellow : .white)
                                    .padding(5)
                                    .background(.black.opacity(0.60), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help(member.isReference ? "Remove Reference Star" : "Use as Reference Anchor")
                        }

                        Spacer()

                        if hovering {
                            Button(action: onReject) {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(.black.opacity(0.60), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Not \(displayName)")
                        }
                    }
                    Spacer()
                }
                .padding(6)
            }

            VStack {
                Spacer()
                HStack {
                    if member.isReference {
                        Text("Anchor")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.yellow.opacity(0.92), in: Capsule())
                            .foregroundStyle(.black)
                    } else if member.isConfirmed {
                        Text("Confirmed")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.86), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    if hovering {
                        Button(action: onInspectFull) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(5)
                                .background(.black.opacity(0.60), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("View Full Image")
                    }
                }
                .padding(6)
            }
        }
        .frame(width: 112, height: 112)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("View Full Image", action: onInspectFull)
            Button(member.isReference ? "Remove Reference Star" : "Use as Reference Anchor", action: onToggleStar)
            Button("Open in Library Viewer", action: onOpenInViewer)
            Divider()
            Button("Not \(displayName)", role: .destructive, action: onReject)
        }
    }
}

// MARK: - Smooth In-Sheet Library Face Picker Overlay

private struct LibraryFacePickerOverlay: View {
    let personID: String
    let personName: String
    let onInspectFull: (InspectedFaceContext) -> Void
    let onClose: () -> Void

    @Environment(LibraryStore.self) private var store

    @State private var faces: [DetectedFaceSummary] = []
    @State private var filterText = ""
    @State private var onlyUnassigned = false
    @State private var hoveredID: String?

    private var filtered: [DetectedFaceSummary] {
        faces.filter { face in
            if face.assignedPersonID == personID { return false }
            if onlyUnassigned && face.assignedPersonID != nil { return false }
            if !filterText.isEmpty {
                let itemName = store.item(withID: face.itemID)?.name.lowercased() ?? ""
                let ownerName = face.assignedPersonID.flatMap { id in store.person(withID: id).map(store.displayName) }?.lowercased() ?? ""
                let q = filterText.lowercased()
                return itemName.contains(q) || ownerName.contains(q)
            }
            return true
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Add Reference Face for \(personName)")
                            .font(.headline)
                        Text("Pick any face to anchor \(personName), or click the expand icon to inspect the full photo.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Done", action: onClose)
                }
                .padding(14)

                Divider()

                HStack(spacing: 12) {
                    TextField("Filter by filename or person…", text: $filterText)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Unmatched faces only", isOn: $onlyUnassigned)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                ScrollView {
                    if filtered.isEmpty {
                        ContentUnavailableView("No matching faces", systemImage: "person.crop.rectangle")
                            .padding(40)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 98, maximum: 112), spacing: 10)], spacing: 10) {
                            ForEach(filtered.prefix(240)) { face in
                                let owner = face.assignedPersonID.flatMap { id in store.person(withID: id).map(store.displayName) } ?? "Unassigned"
                                let openFull = {
                                    let item = store.item(withID: face.itemID)
                                    onInspectFull(InspectedFaceContext(
                                        faceID: face.faceID,
                                        itemID: face.itemID,
                                        faceRect: face.faceRect,
                                        title: item?.name ?? "Photo",
                                        subtitle: "Currently: \(owner)",
                                        mode: .picker(face)
                                    ))
                                }

                                VStack(spacing: 4) {
                                    ZStack(alignment: .topTrailing) {
                                        Button {
                                            Task {
                                                await store.addReferenceFace(face.faceID, to: personID)
                                                onClose()
                                            }
                                        } label: {
                                            FaceCropImage(itemID: face.itemID, faceRect: face.faceRect)
                                                .frame(width: 96, height: 96)
                                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                                                )
                                        }
                                        .buttonStyle(.plain)

                                        if hoveredID == face.faceID {
                                            Button(action: openFull) {
                                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                                    .font(.caption2.weight(.bold))
                                                    .foregroundStyle(.white)
                                                    .padding(4)
                                                    .background(.black.opacity(0.60), in: Circle())
                                            }
                                            .buttonStyle(.plain)
                                            .padding(5)
                                            .help("View Full Image")
                                        }
                                    }
                                    .onHover { inside in hoveredID = inside ? face.faceID : (hoveredID == face.faceID ? nil : hoveredID) }

                                    Text(owner)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .contextMenu {
                                    Button("View Full Image", action: openFull)
                                    Button("Add as Reference Anchor") {
                                        Task {
                                            await store.addReferenceFace(face.faceID, to: personID)
                                            onClose()
                                        }
                                    }
                                }
                            }
                        }
                        .padding(14)
                    }
                }
            }
            .frame(width: 680, height: 540)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.32), radius: 24, y: 10)
        }
        .task {
            faces = await InsightsEngine.shared.allDetectedFaces(existingItemIDs: store.allPhotoIDs, currentPeople: store.people)
        }
    }
}

// MARK: - Instant Full Image Lightbox Overlay for Calibration

private struct InspectedFaceContext: Identifiable {
    enum Mode {
        case doubt(DoubtMatch)
        case member(PersonFaceMember)
        case picker(DetectedFaceSummary)
    }

    var id: String { "\(faceID)|\(itemID)" }
    let faceID: String
    let itemID: String
    let faceRect: CGRect
    let title: String
    let subtitle: String?
    let mode: Mode
}

private struct FullPhotoLightboxOverlay: View {
    let personID: String
    let personName: String
    let context: InspectedFaceContext
    let onClose: () -> Void
    var onPickedFromLibrary: (() -> Void)? = nil

    @Environment(LibraryStore.self) private var store

    @State private var image: NSImage?
    @State private var isLoadingFull = true
    @State private var showFaceBox = true
    @State private var zoomedToFace = false
    @State private var itemFaces: [ItemFacePreview] = []
    @State private var hoveredFaceRect: CGRect?

    private var item: MediaItem? { store.item(withID: context.itemID) }
    private var activeRect: CGRect? { hoveredFaceRect ?? (showFaceBox ? context.faceRect : nil) }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    FaceCropImage(itemID: context.itemID, faceRect: context.faceRect)
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.title)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 6) {
                            if let sub = context.subtitle {
                                Text(sub)
                            }
                            if let date = item?.date {
                                Text("• \(date.formatted(date: .abbreviated, time: .shortened))")
                            }
                            if let w = item?.width, let h = item?.height {
                                Text("• \(w)×\(h)")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }

                    Spacer()

                    if isLoadingFull {
                        ProgressView()
                            .controlSize(.small)
                            .help("Loading full resolution…")
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) { showFaceBox.toggle() }
                    } label: {
                        Label(showFaceBox ? "Hide Box" : "Show Face",
                              systemImage: showFaceBox ? "viewfinder.circle.fill" : "viewfinder.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        withAnimation(.fluid) { zoomedToFace.toggle() }
                    } label: {
                        Label(zoomedToFace ? "Fit Photo" : "Zoom 2×",
                              systemImage: zoomedToFace ? "arrow.down.right.and.arrow.up.left" : "plus.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let item {
                        Button {
                            onClose()
                            store.calibratingPersonID = nil
                            store.openViewer(item, showInfo: true)
                        } label: {
                            Label("Open in Viewer", systemImage: "arrow.up.forward.square")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button("Close", action: onClose)
                }
                .padding(14)

                Divider()

                ZStack {
                    Color.black.opacity(0.92)
                    if let image {
                        GeometryReader { geo in
                            let imgSize = image.size
                            let scale = (imgSize.width > 0 && imgSize.height > 0)
                                ? min(geo.size.width / imgSize.width, geo.size.height / imgSize.height)
                                : 1
                            let fittedW = max(1, imgSize.width * scale)
                            let fittedH = max(1, imgSize.height * scale)
                            let anchorX = max(0.15, min(0.85, context.faceRect.midX))
                            let anchorY = max(0.15, min(0.85, 1.0 - context.faceRect.midY))

                            Image(nsImage: image)
                                .resizable()
                                .scaledToFit()
                                .overlay {
                                    if let r = activeRect {
                                        GeometryReader { imgGeo in
                                            let box = CGRect(
                                                x: r.minX * imgGeo.size.width,
                                                y: (1 - r.maxY) * imgGeo.size.height,
                                                width: r.width * imgGeo.size.width,
                                                height: r.height * imgGeo.size.height
                                            )
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(Color.yellow, lineWidth: zoomedToFace ? 1.5 : 2.5)
                                                .shadow(color: .black.opacity(0.7), radius: 3)
                                                .frame(width: max(14, box.width), height: max(14, box.height))
                                                .position(x: box.midX, y: box.midY)
                                        }
                                    }
                                }
                                .frame(width: fittedW, height: fittedH)
                                .scaleEffect(zoomedToFace ? 2.1 : 1.0, anchor: UnitPoint(x: anchorX, y: anchorY))
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    withAnimation(.fluid) { zoomedToFace.toggle() }
                                }
                        }
                        .padding(10)
                    } else {
                        MinimalLoader(size: 26, color: .white)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !itemFaces.isEmpty {
                    Divider()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Text("People in photo:")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            ForEach(itemFaces) { f in
                                let label: String = {
                                    if let pid = f.personID, let p = store.person(withID: pid) {
                                        return store.displayName(p)
                                    } else if let dpid = f.doubtPersonID, let p = store.person(withID: dpid) {
                                        let pct = Int(((f.doubtConfidence ?? 0.5) * 100).rounded())
                                        return "\(store.displayName(p))? (\(pct)%)"
                                    }
                                    return "Unknown"
                                }()
                                HStack(spacing: 6) {
                                    FaceCropImage(itemID: f.itemID, faceRect: f.faceRect)
                                        .frame(width: 24, height: 24)
                                        .clipShape(Circle())
                                        .overlay(
                                            Circle().stroke(
                                                f.faceID == context.faceID ? Color.yellow : Color.primary.opacity(0.18),
                                                lineWidth: f.faceID == context.faceID ? 1.8 : 1
                                            )
                                        )
                                    Text(label)
                                        .font(.caption)
                                        .foregroundStyle(f.faceID == context.faceID ? .primary : .secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(f.faceID == context.faceID ? 0.12 : 0.05), in: Capsule())
                                .onHover { inside in
                                    hoveredFaceRect = inside ? f.faceRect : nil
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                    .background(.bar)
                }

                Divider()

                HStack(spacing: 10) {
                    switch context.mode {
                    case .doubt(let doubt):
                        Button(role: .destructive) {
                            onClose()
                            Task { await store.rejectFace(doubt.faceID, from: personID) }
                        } label: {
                            Label("Not \(personName)", systemImage: "xmark")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Button("Skip") {
                            onClose()
                            Task { await store.skipDoubt(doubt.faceID, for: personID) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Spacer()

                        Button {
                            onClose()
                            Task { await store.confirmFace(doubt.faceID, for: personID) }
                        } label: {
                            Label("Yes, It's \(personName)", systemImage: "checkmark")
                        }
                        .prominentGlassButton()
                        .controlSize(.large)

                    case .member(let member):
                        Button {
                            onClose()
                            Task { await store.toggleReferenceFace(member.faceID, for: personID) }
                        } label: {
                            Label(member.isReference ? "Remove Anchor Star" : "Use as Reference Anchor",
                                  systemImage: member.isReference ? "star.slash" : "star.fill")
                        }
                        .buttonStyle(.bordered)

                        Button(role: .destructive) {
                            onClose()
                            Task { await store.rejectFace(member.faceID, from: personID) }
                        } label: {
                            Label("Not \(personName)", systemImage: "xmark")
                        }
                        .buttonStyle(.bordered)

                        if let item {
                            Button {
                                onClose()
                                store.ignoreFolder(for: item)
                            } label: {
                                Label("Ignore Folder", systemImage: "folder.badge.minus")
                            }
                            .buttonStyle(.bordered)
                            .help("Hide all photos from “\(store.folderDisplayName(for: item))”")
                        }

                        Spacer()

                        Button("Done", action: onClose)
                            .prominentGlassButton()

                    case .picker(let summary):
                        Spacer()
                        Button("Cancel", action: onClose)
                            .buttonStyle(.bordered)
                        Button {
                            onPickedFromLibrary?()
                            Task { await store.addReferenceFace(summary.faceID, to: personID) }
                        } label: {
                            Label("Add as Reference Anchor for \(personName)", systemImage: "plus")
                        }
                        .prominentGlassButton()
                    }
                }
                .padding(14)
            }
            .frame(maxWidth: 790, maxHeight: 610)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.primary.opacity(0.16), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.38), radius: 28, y: 12)
        }
        .task(id: context.itemID) {
            isLoadingFull = true
            guard let item else {
                isLoadingFull = false
                return
            }
            itemFaces = await store.facePreviews(for: item)
            let account = store.account(for: item)
            image = await ThumbnailService.shared.image(for: item, account: account)
            if item.kind == .photo, let account,
               let full = try? await MediaLoader.shared.image(for: item, account: account, maxPixel: 2400),
               !Task.isCancelled {
                image = full
            }
            isLoadingFull = false
        }
    }
}
