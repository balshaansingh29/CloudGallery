import SwiftUI

/// Round face thumbnail cropped from the person's best photo.
struct PersonAvatar: View {
    let person: Person
    var size: CGFloat = 26
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Circle().fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().scaledToFill().transition(.opacity)
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.5)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: person.id + person.repItemID) { await load() }
    }

    @MainActor
    private func load() async {
        guard let item = store.item(withID: person.repItemID),
              let ns = await ThumbnailService.shared.image(for: item, account: store.account(for: item)),
              let cg = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let w = CGFloat(cg.width), h = CGFloat(cg.height), r = person.repRect
        let crop = CGRect(x: r.minX * w, y: (1 - r.maxY) * h, width: r.width * w, height: r.height * h).integral
        if let face = cg.cropping(to: crop) {
            image = NSImage(cgImage: face, size: NSSize(width: face.width, height: face.height))
        }
    }
}

struct PersonRow: View {
    let person: Person
    @Environment(LibraryStore.self) private var store

    var body: some View {
        Label {
            Text(store.displayName(person)).lineLimit(1)
        } icon: {
            PersonAvatar(person: person)
        }
        .badge(person.itemIDs.count)
        .contextMenu {
            Button("Rename…") { store.promptRename(person) }
            let others = store.people.filter { $0.id != person.id }
            if !others.isEmpty {
                Menu("Merge Into") {
                    ForEach(others.prefix(15)) { other in
                        Button(store.displayName(other)) { Task { await store.mergePerson(person, into: other) } }
                    }
                }
            }
        }
        .transition(.opacity.combined(with: .move(edge: .leading)))
    }
}
