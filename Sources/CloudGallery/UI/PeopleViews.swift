import SwiftUI

// MARK: - Face Crop Image

/// Cropped face preview from an item's thumbnail using normalized Vision coordinates (bottom-left origin).
struct FaceCropImage: View {
    let itemID: String
    let faceRect: CGRect
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                Image(systemName: "person.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .animation(.easeOut(duration: 0.18), value: image != nil)
        .task(id: "\(itemID)|\(faceRect.origin.x)|\(faceRect.origin.y)|\(faceRect.width)") {
            await load()
        }
    }

    @MainActor
    private func load() async {
        guard let item = store.item(withID: itemID),
              let ns = await ThumbnailService.shared.image(for: item, account: store.account(for: item)),
              let cg = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let w = CGFloat(cg.width), h = CGFloat(cg.height), r = faceRect
        let crop = CGRect(x: r.minX * w, y: (1 - r.maxY) * h, width: r.width * w, height: r.height * h).integral
        if let face = cg.cropping(to: crop) {
            image = NSImage(cgImage: face, size: NSSize(width: face.width, height: face.height))
        }
    }
}

/// Full photo thumbnail with optional subtle face highlight box (for doubt review context).
private struct ContextPhotoThumbnail: View {
    let itemID: String
    let highlightRect: CGRect?
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Rectangle().fill(.quaternary)
                if let image {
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
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.yellow, lineWidth: 2)
                                        .shadow(color: .black.opacity(0.6), radius: 2)
                                        .frame(width: max(12, box.width), height: max(12, box.height))
                                        .position(x: box.midX, y: box.midY)
                                }
                            }
                        }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: itemID) {
            guard let item = store.item(withID: itemID) else { return }
            image = await ThumbnailService.shared.image(for: item, account: store.account(for: item))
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

    @State private var tab: Tab = .doubts
    @State private var nameDraft = ""
    @State private var sensitivity = 0.45
    @State private var includeSideProfiles = true
    @State private var previewCounts: (matched: Int, doubt: Int)?
    @State private var showLibraryPicker = false
    @State private var showNewPersonAlert = false
    @State private var newPersonName = ""
    @State private var pendingNewPersonFaceID: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var accent = SystemAccent.shared

    private var person: Person? { store.person(withID: personID) }
    private var displayName: String { person.map { store.displayName($0) } ?? "Person" }

    var body: some View {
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
        .frame(width: 740, height: 610)
        .onAppear { syncFromPerson() }
        .onChange(of: personID) { syncFromPerson() }
        .sheet(isPresented: $showLibraryPicker) {
            LibraryFacePickerSheet(personID: personID, personName: displayName)
                .environment(store)
                .tint(accent.color)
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

    private func header(_ person: Person) -> some View {
        HStack(spacing: 14) {
            PersonAvatar(person: person, size: 54)
                .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 1))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    TextField("Person Name", text: $nameDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.headline)
                        .frame(maxWidth: 230)
                        .onSubmit { saveName() }

                    if nameDraft.trimmingCharacters(in: .whitespaces) != (person.name ?? "") &&
                        !nameDraft.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button("Save Name") { saveName() }
                            .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    Text("\(person.itemIDs.count) photos")
                    Text("•").foregroundStyle(.tertiary)
                    Text("\(person.calibration.referenceFaceIDs.count) reference anchors")
                    Text("•").foregroundStyle(.tertiary)
                    if person.doubtCount > 0 {
                        Text("\(person.doubtCount) in doubt")
                            .foregroundStyle(.orange)
                    } else {
                        Text("No pending doubts")
                            .foregroundStyle(.green)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Done") {
                saveName()
                dismiss()
            }
            .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(16)
    }

    private func tabBar(_ person: Person) -> some View {
        HStack {
            Picker("Calibration Section", selection: $tab) {
                Text(person.doubtCount > 0 ? "Ask Me (\(person.doubtCount))" : "Ask Me")
                    .tag(Tab.doubts)
                Text("Reference Photos (\(person.calibration.referenceFaceIDs.count)/8)")
                    .tag(Tab.references)
                Text("Sensitivity")
                    .tag(Tab.sensitivity)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    // MARK: Tab 1 — Ask the User (Doubtful Faces)

    @ViewBuilder
    private func doubtsView(_ person: Person) -> some View {
        if let doubt = person.doubts.first {
            let item = store.item(withID: doubt.itemID)
            VStack(spacing: 16) {
                HStack {
                    Label("Is this \(displayName)?", systemImage: "questionmark.circle.fill")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(person.doubts.count) left to review")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 18) {
                    VStack(spacing: 8) {
                        FaceCropImage(itemID: doubt.itemID, faceRect: doubt.faceRect)
                            .frame(width: 200, height: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                            )
                        Text("Detected Face")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 8) {
                        ContextPhotoThumbnail(itemID: doubt.itemID, highlightRect: doubt.faceRect)
                            .frame(maxWidth: .infinity, maxHeight: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                            )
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

                // Confidence & explanation bar
                HStack(spacing: 12) {
                    ProgressView(value: doubt.confidence)
                        .frame(width: 110)
                        .tint(doubt.confidence >= 0.70 ? .green : .orange)
                    Text("\(Int((doubt.confidence * 100).rounded()))% match")
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                    Text("— \(doubt.reason)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(doubt.isCurrentlyInGroup ? "Currently in \(displayName)" : "Suggested addition")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                // Action buttons
                HStack(spacing: 12) {
                    Button(role: .destructive) {
                        Task { await store.rejectFace(doubt.faceID, from: person.id) }
                    } label: {
                        Label("Not \(displayName)", systemImage: "xmark")
                            .frame(minWidth: 130)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Menu {
                        let others = store.people.filter { $0.id != person.id }
                        if !others.isEmpty {
                            ForEach(others.prefix(20)) { other in
                                Button(store.displayName(other)) {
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
                        Label("Someone Else…", systemImage: "person.2")
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.large)

                    Button {
                        Task { await store.skipDoubt(doubt.faceID, for: person.id) }
                    } label: {
                        Text("Skip")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Spacer()

                    Button {
                        Task { await store.confirmFace(doubt.faceID, for: person.id) }
                    } label: {
                        Label("Yes, It's \(displayName)", systemImage: "checkmark")
                            .frame(minWidth: 150)
                    }
                    .prominentGlassButton()
                    .controlSize(.large)
                }
            }
            .padding(20)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(.green)
                Text("No doubtful matches for \(displayName)")
                    .font(.title3.weight(.semibold))
                Text("Every detected face for \(displayName) is currently clear. You can still pin best Reference Photos or tune Sensitivity.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                HStack(spacing: 10) {
                    Button("Manage Reference Photos") { tab = .references }
                        .buttonStyle(.bordered)
                    Button("Tune Sensitivity") { tab = .sensitivity }
                        .buttonStyle(.bordered)
                }
            }
            .padding(32)
        }
    }

    // MARK: Tab 2 — Reference Anchor Photos

    private func referencesView(_ person: Person) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reference Anchors (\(person.calibration.referenceFaceIDs.count)/8)")
                        .font(.headline)
                    Text("Star up to 8 clear, varied photos (front, slight angle, glasses/smile). Reject any wrong matches with ✕.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    showLibraryPicker = true
                } label: {
                    Label("Add Photo from Library…", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 130), spacing: 12)], spacing: 12) {
                    ForEach(person.members) { member in
                        ZStack(alignment: .topLeading) {
                            FaceCropImage(itemID: member.itemID, faceRect: member.faceRect)
                                .frame(width: 112, height: 112)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(member.isReference ? Color.yellow : (member.isConfirmed ? Color.green : Color.primary.opacity(0.12)),
                                                lineWidth: member.isReference || member.isConfirmed ? 2.5 : 1)
                                )

                            HStack {
                                Button {
                                    Task { await store.toggleReferenceFace(member.faceID, for: person.id) }
                                } label: {
                                    Image(systemName: member.isReference ? "star.fill" : "star")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(member.isReference ? .yellow : .white)
                                        .padding(5)
                                        .background(.black.opacity(0.55), in: Circle())
                                }
                                .buttonStyle(.plain)
                                .help(member.isReference ? "Remove Reference Star" : "Use as Reference Anchor")

                                Spacer()

                                Button {
                                    Task { await store.rejectFace(member.faceID, from: person.id) }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(5)
                                        .background(.black.opacity(0.55), in: Circle())
                                }
                                .buttonStyle(.plain)
                                .help("Not \(displayName)")
                            }
                            .padding(6)

                            VStack {
                                Spacer()
                                HStack {
                                    if member.isReference {
                                        Text("Anchor")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.yellow.opacity(0.9), in: Capsule())
                                            .foregroundStyle(.black)
                                    } else if member.isConfirmed {
                                        Text("Confirmed")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.green.opacity(0.85), in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                    Spacer()
                                }
                                .padding(6)
                            }
                        }
                        .frame(width: 112, height: 112)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    // MARK: Tab 3 — Per-Person Sensitivity & Tuning

    private func sensitivityView(_ person: Person) -> some View {
        Form {
            Section("Match Strictness for \(displayName)") {
                VStack(alignment: .leading, spacing: 10) {
                    Slider(value: $sensitivity, in: 0...1, step: 0.05)
                        .onChange(of: sensitivity) { refreshPreview() }

                    HStack {
                        Text("Strict\n(Fewer false positives)")
                            .multilineTextAlignment(.leading)
                        Spacer()
                        Text("Balanced")
                            .fontWeight(.medium)
                        Spacer()
                        Text("Broad\n(More angles & ages)")
                            .multilineTextAlignment(.trailing)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)

                if let previewCounts {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(accent.color)
                        Text("Live preview: **\(previewCounts.matched)** matched photos • **\(previewCounts.doubt)** uncertain to review")
                            .font(.callout)
                    }
                    .padding(.vertical, 2)
                }

                Toggle("Include side-profile and lower-detail faces automatically", isOn: $includeSideProfiles)
                    .onChange(of: includeSideProfiles) { refreshPreview() }
            }

            Section("Actions") {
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
        }
        .formStyle(.grouped)
    }

    private func footer(_ person: Person) -> some View {
        HStack {
            Text("Tip: Reference stars + \"Yes / Not \(displayName)\" feedback immediately improve matching across your library.")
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
        .padding(.horizontal, 16)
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

// MARK: - Library Face Picker (Teach Missed Photos)

private struct LibraryFacePickerSheet: View {
    let personID: String
    let personName: String
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var faces: [DetectedFaceSummary] = []
    @State private var filterText = ""
    @State private var onlyUnassigned = false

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
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add Reference Face for \(personName)")
                        .font(.headline)
                    Text("Pick any detected face from your library to teach Cloud Gallery who \(personName) is.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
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
                            Button {
                                Task {
                                    await store.addReferenceFace(face.faceID, to: personID)
                                    dismiss()
                                }
                            } label: {
                                VStack(spacing: 4) {
                                    FaceCropImage(itemID: face.itemID, faceRect: face.faceRect)
                                        .frame(width: 96, height: 96)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                                        )
                                    Text(face.assignedPersonID.flatMap { id in store.person(withID: id).map(store.displayName) } ?? "Unassigned")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(width: 600, height: 500)
        .task {
            faces = await InsightsEngine.shared.allDetectedFaces(existingItemIDs: store.allPhotoIDs, currentPeople: store.people)
        }
    }
}
