import AppKit
import CoreLocation
import Foundation
import Vision

// MARK: - Models

struct FaceRecord: Codable, Sendable {
    var id: String
    var itemID: String
    var x: Double, y: Double, w: Double, h: Double      // normalized, Vision coordinates (origin bottom-left)
    var print: Data                                     // archived VNFeaturePrintObservation
}

struct Person: Identifiable, Hashable, Sendable {
    let id: String
    var name: String?
    var itemIDs: [String]
    var repItemID: String
    var repRect: CGRect                                 // normalized, origin bottom-left
}

struct PlaceGroup: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    var count: Int
}

enum PlaceKey {
    /// ~11 km grid cells: coarse enough to geocode a library with a few hundred requests.
    static func cell(_ lat: Double, _ lon: Double) -> String {
        "\(Int((lat * 10).rounded(.down)))_\(Int((lon * 10).rounded(.down)))"
    }
    static func isValid(_ lat: Double?, _ lon: Double?) -> Bool {
        guard let lat, let lon else { return false }
        return lat.isFinite && lon.isFinite && abs(lat) <= 90 && abs(lon) <= 180
            && !(lat == 0 && lon == 0)
    }
}

// MARK: - Engine

/// On-device face grouping (Vision) and place naming (reverse geocoding). Face scanning uses the
/// small cached thumbnails, so nothing extra is downloaded. Results are kept in Application Support.
actor InsightsEngine {
    static let shared = InsightsEngine()

    /// Feature-print distance under which two faces count as the same person. Lower = stricter.
    static let threshold: Float = 0.7

    private struct Saved: Codable {
        var faces: [FaceRecord] = []
        var scanned: [String: String] = [:]        // item ID → version tag when scanned
        var names: [String: String] = [:]          // person ID → name
        var merges: [String: String] = [:]         // person ID → person ID it was merged into
        var cells: [String: String] = [:]          // place cell → place name ("" = nothing found)
    }

    private var data = Saved()
    private var loaded = false
    private var observations: [String: VNFeaturePrintObservation] = [:]

    private var fileURL: URL { AppPaths.support.appendingPathComponent("insights.json") }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        if let raw = try? Data(contentsOf: fileURL), let s = try? JSONDecoder().decode(Saved.self, from: raw) { data = s }
    }

    private func save() {
        if let raw = try? JSONEncoder().encode(data) { try? raw.write(to: fileURL, options: .atomic) }
    }

    func reset() {
        data = Saved(); observations = [:]; loaded = true
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: Faces

    func scanFaces(
        items: [MediaItem],
        image: @Sendable (MediaItem) async -> CGImage?,
        progress: @Sendable (Int, Int) async -> Void
    ) async {
        ensureLoaded()
        let todo = items.filter { $0.kind == .photo && data.scanned[$0.id] != ($0.versionTag ?? "") }
        guard !todo.isEmpty else { return }
        var done = 0
        for item in todo {
            if Task.isCancelled { break }
            if let cg = await image(item) {
                data.faces.removeAll { $0.itemID == item.id }
                detect(in: cg, itemID: item.id)
                data.scanned[item.id] = item.versionTag ?? ""
            }
            done += 1
            if done % 25 == 0 { await progress(done, todo.count); save() }
        }
        save()
    }

    private func detect(in cg: CGImage, itemID: String) {
        let request = VNDetectFaceRectanglesRequest()
        guard (try? VNImageRequestHandler(cgImage: cg).perform([request])) != nil,
              let faces = request.results else { return }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        for face in faces where face.boundingBox.width > 0.05 && face.boundingBox.height > 0.05 {
            let b = face.boundingBox
            let pad: CGFloat = 0.25
            let padded = CGRect(x: b.minX - b.width * pad, y: b.minY - b.height * pad,
                                width: b.width * (1 + 2 * pad), height: b.height * (1 + 2 * pad))
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !padded.isNull, padded.width > 0, padded.height > 0 else { continue }
            let px = CGRect(x: padded.minX * w, y: (1 - padded.maxY) * h,
                            width: padded.width * w, height: padded.height * h).integral
            guard let crop = cg.cropping(to: px) else { continue }

            let print = VNGenerateImageFeaturePrintRequest()
            print.imageCropAndScaleOption = .scaleFill
            guard (try? VNImageRequestHandler(cgImage: crop).perform([print])) != nil,
                  let obs = print.results?.first,
                  let archived = try? NSKeyedArchiver.archivedData(withRootObject: obs, requiringSecureCoding: true)
            else { continue }
            let id = UUID().uuidString
            data.faces.append(FaceRecord(id: id, itemID: itemID, x: padded.minX, y: padded.minY,
                                         w: padded.width, h: padded.height, print: archived))
            observations[id] = obs
        }
    }

    private func observation(_ face: FaceRecord) -> VNFeaturePrintObservation? {
        if let o = observations[face.id] { return o }
        guard let o = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: face.print)
        else { return nil }
        observations[face.id] = o
        return o
    }

    /// Greedy clustering: each face joins the closest existing group if it is near enough, otherwise starts one.
    func people(existingItemIDs: Set<String>) -> [Person] {
        ensureLoaded()
        let faces = data.faces.filter { existingItemIDs.contains($0.itemID) }
        var clusters: [[Int]] = []
        let sampleSize = faces.count > 6_000 ? 2 : 5

        for (i, face) in faces.enumerated() {
            guard let obs = observation(face) else { continue }
            var best = -1
            var bestDistance = Float.greatestFiniteMagnitude
            for (ci, cluster) in clusters.enumerated() {
                for j in cluster.prefix(sampleSize) {
                    guard let other = observation(faces[j]) else { continue }
                    var d: Float = 0
                    if (try? obs.computeDistance(&d, to: other)) != nil, d < bestDistance { bestDistance = d; best = ci }
                }
            }
            if best >= 0, bestDistance < Self.threshold { clusters[best].append(i) } else { clusters.append([i]) }
        }

        // Fold manual merges together.
        func resolve(_ id: String) -> String {
            var id = id, hops = 0
            while let next = data.merges[id], hops < 20 { id = next; hops += 1 }
            return id
        }
        var grouped: [String: [FaceRecord]] = [:]
        for cluster in clusters {
            let members = cluster.map { faces[$0] }
            grouped[resolve(members[0].id), default: []].append(contentsOf: members)
        }

        var people: [Person] = []
        for (id, members) in grouped {
            let items = Array(Set(members.map(\.itemID)))
            guard items.count >= 2 || data.names[id] != nil else { continue }       // hide one-off faces
            let rep = members.max { $0.w * $0.h < $1.w * $1.h } ?? members[0]
            people.append(Person(id: id, name: data.names[id], itemIDs: items, repItemID: rep.itemID,
                                 repRect: CGRect(x: rep.x, y: rep.y, width: rep.w, height: rep.h)))
        }
        return people.sorted { $0.itemIDs.count != $1.itemIDs.count ? $0.itemIDs.count > $1.itemIDs.count : $0.id < $1.id }
    }

    func rename(_ id: String, to name: String) { ensureLoaded(); data.names[id] = name; save() }

    func merge(_ id: String, into target: String) {
        ensureLoaded()
        guard id != target else { return }
        data.merges[id] = target
        if data.names[target] == nil, let n = data.names[id] { data.names[target] = n }
        data.names[id] = nil
        save()
    }

    // MARK: Places

    func placeNames() -> [String: String] { ensureLoaded(); return data.cells }

    /// Names new map cells with Apple's geocoder, politely: one request about every 1.2 s.
    func geocode(cells: [(key: String, lat: Double, lon: Double)], onUpdate: @Sendable () async -> Void) async {
        ensureLoaded()
        let geocoder = CLGeocoder()
        var sinceUpdate = 0
        for cell in cells where data.cells[cell.key] == nil {
            if Task.isCancelled { break }
            do {
                let marks = try await geocoder.reverseGeocodeLocation(
                    CLLocation(latitude: cell.lat, longitude: cell.lon))
                let mark = marks.first
                let name = mark?.locality ?? mark?.subAdministrativeArea ?? mark?.administrativeArea
                    ?? mark?.country ?? mark?.ocean ?? ""
                data.cells[cell.key] = name
            } catch let error as CLError where error.code == .geocodeFoundNoResult {
                data.cells[cell.key] = ""
            } catch {
                break                                   // offline or rate limited: try again next time
            }
            sinceUpdate += 1
            if sinceUpdate % 8 == 0 { save(); await onUpdate() }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        save()
        await onUpdate()
    }
}
