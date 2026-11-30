import AppKit
import CoreImage
import SwiftUI

// MARK: - Model

@MainActor
@Observable
final class PhotoEditModel {
    var state = EditState()
    var preview: NSImage?
    var cropMode = false
    var aspect: CropAspect = .free
    var loadError: String?

    @ObservationIgnored private var source: CIImage?
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    /// Size of the oriented (rotated/flipped) but uncropped image, in source pixels.
    var orientedSize: CGSize {
        guard let e = source?.extent else { return .zero }
        return state.quarterTurns % 2 == 0 ? e.size : CGSize(width: e.height, height: e.width)
    }

    var aspectRatio: CGFloat? { aspect.ratio(original: orientedSize) }

    func load(item: MediaItem, account: Account?) async {
        guard let account else { loadError = "This source is no longer connected."; return }
        do {
            let image = try await MediaLoader.shared.image(for: item, account: account)
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw GalleryError.unsupported("This image format can't be edited.")
            }
            var ci = CIImage(cgImage: cg)
            // Edit a ≤1800 px proxy for responsive sliders; saving re-renders from the full-size original.
            let longest = max(ci.extent.width, ci.extent.height)
            if longest > 1800 {
                let s = 1800 / longest
                ci = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            }
            source = ci
            scheduleRender()
        } catch {
            loadError = error.localizedDescription
        }
    }

    func scheduleRender() {
        guard let source else { return }
        renderTask?.cancel()
        generation += 1
        let gen = generation
        let state = self.state
        let includeCrop = !cropMode

        renderTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 16_000_000)       // coalesce slider drags
            guard !Task.isCancelled else { return }
            let image = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                let out = ImageEditor.apply(source, state: state, includeCrop: includeCrop)
                guard let cg = ImageEditor.render(out) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
            guard let self, !Task.isCancelled, self.generation == gen, let image else { return }
            self.preview = image
        }
    }

    // MARK: Orientation (resets the crop, since it's defined on the oriented image)

    func rotate(clockwise: Bool) {
        let d = clockwise ? 1 : -1
        // When mirrored, a visible clockwise turn is a counter-clockwise turn of the underlying rotation.
        state.quarterTurns = ((state.quarterTurns + (state.flipHorizontal ? -d : d)) % 4 + 4) % 4
        state.crop = EditState.fullCrop
    }

    func flipHorizontally() {
        state.flipHorizontal.toggle()
        state.crop = EditState.fullCrop
    }

    func flipVertically() {
        state.flipHorizontal.toggle()
        state.quarterTurns = (state.quarterTurns + 2) % 4
        state.crop = EditState.fullCrop
    }

    func applyAspect() {
        guard let r = aspectRatio, orientedSize.height > 0 else { return }
        let k = orientedSize.width / (r * orientedSize.height)      // normalised height = width × k
        var w: CGFloat = 1, h: CGFloat = k
        if h > 1 { h = 1; w = 1 / k }
        state.crop = CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }
}

enum EditTab: String, CaseIterable, Identifiable {
    case adjust = "Adjust", filters = "Filters", crop = "Crop"
    var id: String { rawValue }
}

// MARK: - Editor

struct PhotoEditorView: View {
    let item: MediaItem
    @Environment(LibraryStore.self) private var store

    @State private var model = PhotoEditModel()
    @State private var accent = SystemAccent.shared
    @State private var tab: EditTab = .adjust
    @State private var isSaving = false
    @State private var confirmReplace = false
    @State private var errorText: String?
    @FocusState private var focused: Bool

    private var account: Account? { store.account(for: item) }
    private var isFolderSource: Bool { account?.kind == .local }
    private var canReplace: Bool { isFolderSource && EditSaver.output(for: item.name).canReplace }

    var body: some View {
        ZStack {
            Color.black.opacity(0.97).ignoresSafeArea()

            HStack(spacing: 0) {
                canvas
                panel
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
        .task(id: item.id) { await model.load(item: item, account: account) }
        .onChange(of: model.state) { model.scheduleRender() }
        .onChange(of: tab) {
            model.cropMode = (tab == .crop)
            model.scheduleRender()
        }
        .confirmationDialog("Replace the original photo?", isPresented: $confirmReplace, titleVisibility: .visible) {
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
                    Text("Cancel").padding(.horizontal, 6)
                        .frame(height: 38)
                }
                .buttonStyle(.pressable)
                .glassSurface(in: Capsule(), interactive: true)

                Text("Edit").font(.headline)
                Text(item.name).font(.callout).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                Spacer()

                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange).lineLimit(1)
                }
                if isSaving { MinimalLoader(size: 14, lineWidth: 1.6, color: .white) }

                Menu {
                    if isFolderSource {
                        Button("Save as Copy") { Task { await save(.copy) } }
                        if canReplace { Button("Replace Original…") { confirmReplace = true } }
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
                .disabled(model.state.isIdentity || isSaving)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: Canvas

    private var canvas: some View {
        GeometryReader { geo in
            ZStack {
                if let preview = model.preview {
                    let rect = Self.fit(preview.size, in: geo.size, inset: 28, top: 70)
                    Image(nsImage: preview)
                        .resizable()
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                    if model.cropMode {
                        CropOverlay(crop: $model.state.crop,
                                    imageSize: model.orientedSize,
                                    lockedRatio: model.aspectRatio,
                                    displayRect: rect)
                    }
                } else if let error = model.loadError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.white)
                } else {
                    MinimalLoader(size: 30, color: .white)
                }
            }
            .coordinateSpace(name: "canvas")
        }
    }

    private static func fit(_ size: CGSize, in container: CGSize, inset: CGFloat, top: CGFloat) -> CGRect {
        let avail = CGSize(width: max(container.width - inset * 2, 10),
                           height: max(container.height - top - inset, 10))
        guard size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: avail) }
        let scale = min(avail.width / size.width, avail.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: inset + (avail.width - w) / 2, y: top + (avail.height - h) / 2, width: w, height: h)
    }

    // MARK: Side panel

    private var panel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $tab) {
                ForEach(EditTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case .adjust: adjustTab
                    case .filters: filtersTab
                    case .crop: cropTab
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button("Reset All") {
                model.state = EditState()
                model.aspect = .free
            }
            .disabled(model.state.isIdentity)
        }
        .padding(18)
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .glassSurface(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.top, 64)
        .padding([.trailing, .bottom], 12)
        .foregroundStyle(.white)
    }

    private var adjustTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Auto Enhance", isOn: $model.state.autoEnhance)
            Divider()
            slider("Exposure", $model.state.exposure, -2...2, neutral: 0)
            slider("Brightness", $model.state.brightness, -0.5...0.5, neutral: 0)
            slider("Contrast", $model.state.contrast, 0.5...1.5, neutral: 1)
            slider("Saturation", $model.state.saturation, 0...2, neutral: 1)
            slider("Highlights", $model.state.highlights, 0...1, neutral: 0)
            slider("Shadows", $model.state.shadows, -1...1, neutral: 0)
            slider("Warmth", $model.state.warmth, -1...1, neutral: 0)
            slider("Sharpness", $model.state.sharpness, 0...2, neutral: 0)
            slider("Vignette", $model.state.vignette, 0...1, neutral: 0)
        }
    }

    private var filtersTab: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 8)], spacing: 8) {
            ForEach(FilterPreset.allCases) { preset in
                Button {
                    model.state.filter = preset
                } label: {
                    Text(preset.title)
                        .font(.callout)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(model.state.filter == preset ? accent.color.opacity(0.7) : Color.white.opacity(0.1),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.pressable)
            }
        }
    }

    private var cropTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Aspect").font(.subheadline).foregroundStyle(.white.opacity(0.6))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 8) {
                ForEach(CropAspect.allCases) { a in
                    Button {
                        model.aspect = a
                        if a == .free { return }
                        model.applyAspect()
                    } label: {
                        Text(a.title)
                            .font(.callout)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(model.aspect == a ? accent.color.opacity(0.7) : Color.white.opacity(0.1),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.pressable)
                }
            }

            Text("Orientation").font(.subheadline).foregroundStyle(.white.opacity(0.6))
            HStack(spacing: 10) {
                iconButton("rotate.left", "Rotate left") { model.rotate(clockwise: false) }
                iconButton("rotate.right", "Rotate right") { model.rotate(clockwise: true) }
                iconButton("arrow.left.and.right.righttriangle.left.righttriangle.right", "Flip horizontally") {
                    model.flipHorizontally()
                }
                iconButton("arrow.up.and.down.righttriangle.up.righttriangle.down", "Flip vertically") {
                    model.flipVertically()
                }
            }

            Button("Reset Crop") {
                model.state.crop = EditState.fullCrop
                model.aspect = .free
            }
            .disabled(model.state.crop == EditState.fullCrop)

            Text("Drag the corners to crop, or drag inside the frame to move it.")
                .font(.caption).foregroundStyle(.white.opacity(0.6))
        }
    }

    // MARK: Pieces

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, neutral: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.6))
                Button { value.wrappedValue = neutral } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                }
                .buttonStyle(.pressable)
                .opacity(value.wrappedValue == neutral ? 0.25 : 1)
                .disabled(value.wrappedValue == neutral)
                .help("Reset \(title)")
            }
            Slider(value: value, in: range)
        }
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 44, height: 40)
                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.pressable)
        .help(help)
    }

    // MARK: Saving

    @MainActor
    private func save(_ mode: SaveMode) async {
        guard let account else { return }
        errorText = nil
        isSaving = true
        defer { isSaving = false }
        do {
            try await EditSaver.savePhoto(item: item, account: account, state: model.state, mode: mode)
            if account.kind == .local { store.sync(account) }      // pick up the new / changed file
            store.endEditing()
        } catch GalleryError.cancelled {
            // user dismissed the save panel
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Crop overlay

private enum CropCorner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }

struct CropOverlay: View {
    @Binding var crop: CGRect              // normalised, top-left origin
    let imageSize: CGSize                  // oriented image size in pixels (for aspect locking)
    let lockedRatio: CGFloat?              // width / height, or nil for free-form
    let displayRect: CGRect                // where the image sits in the canvas

    @State private var dragStart: CGRect?

    private var pixelRect: CGRect {
        CGRect(x: displayRect.minX + crop.minX * displayRect.width,
               y: displayRect.minY + crop.minY * displayRect.height,
               width: crop.width * displayRect.width,
               height: crop.height * displayRect.height)
    }

    var body: some View {
        let r = pixelRect
        ZStack {
            // Dim everything outside the crop frame.
            Path { p in
                p.addRect(displayRect)
                p.addRect(r)
            }
            .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            // Frame + rule-of-thirds grid.
            Path { p in
                p.addRect(r)
                for i in 1...2 {
                    let x = r.minX + r.width * CGFloat(i) / 3
                    let y = r.minY + r.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                    p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.85), lineWidth: 1)
            .allowsHitTesting(false)

            // Drag inside the frame to move it.
            Rectangle()
                .fill(Color.white.opacity(0.001))
                .frame(width: max(r.width - 28, 1), height: max(r.height - 28, 1))
                .position(x: r.midX, y: r.midY)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("canvas"))
                        .onChanged { v in
                            if dragStart == nil { dragStart = crop }
                            guard let s = dragStart else { return }
                            let x = min(max(s.minX + v.translation.width / displayRect.width, 0), 1 - s.width)
                            let y = min(max(s.minY + v.translation.height / displayRect.height, 0), 1 - s.height)
                            crop = CGRect(x: x, y: y, width: s.width, height: s.height)
                        }
                        .onEnded { _ in dragStart = nil }
                )

            ForEach(CropCorner.allCases, id: \.self) { corner in
                Circle()
                    .fill(Color.white)
                    .frame(width: 18, height: 18)
                    .shadow(radius: 2)
                    .position(point(of: corner, in: r))
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("canvas"))
                            .onChanged { v in drag(corner, to: v.location) }
                    )
            }
        }
    }

    private func point(of corner: CropCorner, in r: CGRect) -> CGPoint {
        switch corner {
        case .topLeft: CGPoint(x: r.minX, y: r.minY)
        case .topRight: CGPoint(x: r.maxX, y: r.minY)
        case .bottomLeft: CGPoint(x: r.minX, y: r.maxY)
        case .bottomRight: CGPoint(x: r.maxX, y: r.maxY)
        }
    }

    /// Resizes the frame by dragging one corner while the opposite corner stays fixed.
    private func drag(_ corner: CropCorner, to location: CGPoint) {
        let nx = min(max((location.x - displayRect.minX) / displayRect.width, 0), 1)
        let ny = min(max((location.y - displayRect.minY) / displayRect.height, 0), 1)

        let left = corner == .topLeft || corner == .bottomLeft
        let top = corner == .topLeft || corner == .topRight
        let ax = left ? crop.maxX : crop.minX           // fixed (anchor) corner
        let ay = top ? crop.maxY : crop.minY
        let maxW = left ? ax : 1 - ax
        let maxH = top ? ay : 1 - ay

        var w = min(max(abs(nx - ax), 0.04), maxW)
        var h = min(max(abs(ny - ay), 0.04), maxH)

        if let ratio = lockedRatio, imageSize.height > 0 {
            let k = imageSize.width / (ratio * imageSize.height)     // normalised height = width × k
            h = w * k
            if h > maxH { h = maxH; w = h / k }
            if w > maxW { w = maxW; h = w * k }
        }
        crop = CGRect(x: left ? ax - w : ax, y: top ? ay - h : ay, width: w, height: h)
    }
}
