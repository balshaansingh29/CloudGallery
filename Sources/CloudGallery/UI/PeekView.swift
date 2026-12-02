import AVFoundation
import SwiftUI

/// Quick look at a photo without opening the viewer. Space or a Force Touch press opens it; Space, Esc
/// or a click closes it; arrow keys move to the neighbouring photo; Return opens the full viewer.
struct PeekView: View {
    let item: MediaItem
    @Environment(LibraryStore.self) private var store
    @State private var image: NSImage?
    @State private var faces: [ItemFacePreview] = []

    var body: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { store.endPeek() }

            VStack(spacing: 12) {
                ZStack {
                    if let image {
                        Image(nsImage: image)
                            .resizable().scaledToFit()
                            .transition(.opacity)
                    } else {
                        MinimalLoader(size: 22)
                            .frame(width: 220, height: 160)
                    }
                    if item.kind == .video {
                        Image(systemName: "play.fill")
                            .font(.title)
                            .foregroundStyle(.white)
                            .shadow(radius: 4)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(spacing: 6) {
                    VStack(spacing: 2) {
                        Text(item.name).font(.callout.weight(.medium)).lineLimit(1)
                        Text(item.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    let namedFaces = faces.filter { $0.personID != nil || $0.doubtPersonID != nil }
                    if !namedFaces.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(namedFaces.prefix(6)) { f in
                                    let label: String = {
                                        if let pid = f.personID, let p = store.person(withID: pid) {
                                            return store.displayName(p)
                                        }
                                        if let dpid = f.doubtPersonID, let p = store.person(withID: dpid) {
                                            return "\(store.displayName(p))?"
                                        }
                                        return "Person"
                                    }()
                                    HStack(spacing: 5) {
                                        FaceCropImage(itemID: f.itemID, faceRect: f.faceRect, frameTime: f.frameTime)
                                            .frame(width: 22, height: 22)
                                            .clipShape(Circle())
                                        Text(label)
                                            .font(.caption2.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.08), in: Capsule())
                                }
                            }
                        }
                        .frame(maxHeight: 28)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: 760, maxHeight: 640)
            .glassSurface(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
            .padding(40)
            .contextMenu {
                Button("Open in Viewer") {
                    store.endPeek()
                    store.openViewer(item)
                }
                Button("Ignore Folder “\(store.folderDisplayName(for: item))”", systemImage: "folder.badge.minus") {
                    store.ignoreFolder(for: item)
                }
            }
            .id(item.id)
            .transition(.scale(scale: 0.92).combined(with: .opacity))
        }
        .animation(.easeOut(duration: 0.18), value: image != nil)
        .task(id: item.id) {
            image = nil
            faces = await store.facePreviews(for: item)
            let account = store.account(for: item)
            // Show the cached thumbnail immediately, then swap in a sharper version.
            image = await ThumbnailService.shared.image(for: item, account: account)
            if item.kind == .photo, let account,
               let full = try? await MediaLoader.shared.image(for: item, account: account, maxPixel: 2048) {
                image = full
            }
        }
        .onChange(of: store.people) {
            Task { faces = await store.facePreviews(for: item) }
        }
    }
}
