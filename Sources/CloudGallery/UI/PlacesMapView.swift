import MapKit
import SwiftUI

/// Photos with GPS data on a map, grouped into clusters that split as you zoom in.
struct PlacesMapView: View {
    @Environment(LibraryStore.self) private var store
    @State private var position: MapCameraPosition = .automatic
    @State private var spanDegrees: Double = 120
    @State private var clusters: [PlaceCluster] = []

    private var located: [MediaItem] { store.flat.filter { PlaceKey.isValid($0.latitude, $0.longitude) } }

    var body: some View {
        let accounts = Dictionary(store.accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        ZStack {
            if clusters.isEmpty {
                ContentUnavailableView(
                    "No places yet", systemImage: "map",
                    description: Text("Photos with GPS data from folders on this Mac appear here."))
            } else {
                Map(position: $position) {
                    ForEach(clusters) { cluster in
                        Annotation("", coordinate: cluster.coordinate, anchor: .center) {
                            // Plain values only: map annotations are hosted separately from the main view tree.
                            ClusterPin(first: cluster.items[0], count: cluster.items.count,
                                       account: accounts[cluster.items[0].accountID])
                                .onTapGesture { tap(cluster) }
                        }
                    }
                }
                .mapStyle(.standard)
                .onMapCameraChange(frequency: .onEnd) { context in
                    let span = context.region.span.latitudeDelta
                    if span.isFinite, span > 0 { spanDegrees = min(span, 180) }
                }
            }
        }
        .softTopScrollEdge()
        .task(id: ClusterKey(count: store.flat.count, span: (spanDegrees * 8).rounded())) {
            let items = located
            let span = spanDegrees
            let result = await Task.detached(priority: .userInitiated) { PlaceCluster.make(items, span: span) }.value
            withAnimation(.fluid) { clusters = result }
        }
    }

    private struct ClusterKey: Hashable { let count: Int; let span: Double }

    private func tap(_ cluster: PlaceCluster) {
        if cluster.items.count == 1 || spanDegrees < 0.003 {
            store.openViewer(cluster.items[0])
            return
        }
        let next = max(spanDegrees / 3, 0.002)
        withAnimation(.fluid) {
            position = .region(MKCoordinateRegion(
                center: cluster.coordinate,
                span: MKCoordinateSpan(latitudeDelta: next, longitudeDelta: next)))
        }
    }
}

struct PlaceCluster: Identifiable, Sendable {
    let id: String
    let latitude: Double
    let longitude: Double
    let items: [MediaItem]

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }

    /// Buckets items into a grid that shrinks as the map zooms in. Skips anything with an invalid coordinate.
    static func make(_ items: [MediaItem], span: Double) -> [PlaceCluster] {
        let cell = max(span / 9, 0.0002)
        var buckets: [String: [MediaItem]] = [:]
        for item in items {
            guard PlaceKey.isValid(item.latitude, item.longitude),
                  let lat = item.latitude, let lon = item.longitude else { continue }
            let key = "\(Int64((lat / cell).rounded(.down)))|\(Int64((lon / cell).rounded(.down)))"
            buckets[key, default: []].append(item)
        }
        return buckets.compactMap { key, group in
            let lats = group.compactMap(\.latitude), lons = group.compactMap(\.longitude)
            guard !lats.isEmpty, lats.count == lons.count else { return nil }
            return PlaceCluster(id: key, latitude: lats.reduce(0, +) / Double(lats.count),
                                longitude: lons.reduce(0, +) / Double(lons.count), items: group)
        }
    }
}

private struct ClusterPin: View {
    let first: MediaItem
    let count: Int
    let account: Account?
    @State private var accent = SystemAccent.shared
    @State private var image: NSImage?

    var body: some View {
        let displayImage = image ?? ThumbnailService.shared.cachedImage(for: first)
        ZStack(alignment: .topTrailing) {
            ZStack {
                Rectangle().fill(.thinMaterial)
                if let displayImage { Image(nsImage: displayImage).resizable().scaledToFill() }
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white, lineWidth: 2.5) }
            .shadow(color: .black.opacity(0.3), radius: 5, y: 2)

            if count > 1 {
                Text("\(count)")
                    .font(.caption2.weight(.bold)).monospacedDigit()
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(accent.color, in: Capsule())
                    .foregroundStyle(.white)
                    .offset(x: 8, y: -8)
            }
        }
        .task(id: first.id) {
            if let hit = ThumbnailService.shared.cachedImage(for: first) {
                if image !== hit { image = hit }
                return
            }
            image = await ThumbnailService.shared.image(for: first, account: account)
        }
    }
}
