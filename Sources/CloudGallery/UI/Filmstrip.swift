import SwiftUI

/// Scrollable strip of small previews along the bottom of the viewer. Click to jump; follows the current photo.
struct FilmstripView: View {
    @Environment(LibraryStore.self) private var store

    private let cell: CGFloat = 54

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
                    ForEach(store.flat) { item in
                        FilmstripCell(item: item, isCurrent: item.id == store.viewerItemID, size: cell)
                            .id(item.id)
                            .onTapGesture { store.jumpViewer(to: item) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .frame(height: cell + 16)
            .frame(maxWidth: 720)
            .onHover { store.pointerOverFilmstrip = $0 }
            .onDisappear { store.pointerOverFilmstrip = false }
            .glassSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onChange(of: store.viewerItemID) { _, id in
                guard let id else { return }
                withAnimation(.fluid) { proxy.scrollTo(id, anchor: .center) }
            }
            .onAppear {
                if let id = store.viewerItemID { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .padding(.horizontal, 24)
    }
}

private struct FilmstripCell: View {
    @Environment(LibraryStore.self) private var store
    let item: MediaItem
    let isCurrent: Bool
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        let displayImage = image ?? ThumbnailService.shared.cachedImage(for: item)
        ZStack {
            Rectangle().fill(.white.opacity(0.08))
            if let displayImage {
                Image(nsImage: displayImage).resizable().scaledToFill()
            }
            if item.kind == .video {
                Image(systemName: "play.fill").font(.caption2).foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(.white, lineWidth: isCurrent ? 2 : 0)
        }
        .scaleEffect(isCurrent ? 1.08 : 1)
        .opacity(isCurrent ? 1 : 0.75)
        .animation(.fluid, value: isCurrent)
        .contentShape(Rectangle())
        .task(id: item.id) {
            if let hit = ThumbnailService.shared.cachedImage(for: item) {
                if image !== hit { image = hit }
                return
            }
            image = await ThumbnailService.shared.image(for: item, account: store.account(for: item))
        }
    }
}
