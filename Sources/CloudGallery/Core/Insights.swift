import Accelerate
import AppKit
import CoreImage
import CoreLocation
import CoreML
import Foundation
import Vision

// MARK: - Models

struct FaceRecord: Codable, Sendable {
    var id: String
    var itemID: String
    /// Padded normalized bounding box (Vision coordinates, origin bottom-left) for avatar/preview crops.
    var x: Double, y: Double, w: Double, h: Double
    /// Tight normalized face bounding box (Vision coordinates, origin bottom-left).
    var tx: Double?, ty: Double?, tw: Double?, th: Double?
    /// Legacy archived VNFeaturePrintObservation (kept optional for backward compatibility).
    var print: Data?
    /// L2-normalized 128-D SFace identity embedding from 5-landmark aligned 112x112 face crop (with flip TTA).
    var featureVec: [Float]?
    /// Legacy 20-D landmark descriptor (unused in v3, kept optional for Codable compatibility).
    var landmarkVec: [Float]?
    /// Vision face capture quality (0...1).
    var quality: Float?
    /// Estimated head yaw in radians (0 = frontal).
    var yaw: Float?
    /// Estimated head roll in radians.
    var roll: Float?
    /// Minimum pixel dimension of the detected face box in the scanned image.
    var minFacePixels: Float?

    var paddedRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    var tightRect: CGRect {
        if let tx, let ty, let tw, let th { return CGRect(x: tx, y: ty, width: tw, height: th) }
        return paddedRect
    }
}

struct PersonCalibration: Codable, Hashable, Sendable {
    /// 0.0 (Strict) ... 0.5 (Balanced) ... 1.0 (Broad). Default 0.45.
    var sensitivity: Double = 0.45
    /// Allow side-profile / lower-quality faces to match automatically when close.
    var includeSideProfiles: Bool = true
    /// User-selected best reference anchor face IDs (max 8).
    var referenceFaceIDs: [String] = []
    /// Faces explicitly confirmed by the user as belonging to this person.
    var confirmedFaceIDs: [String] = []
    /// Faces explicitly rejected by the user ("Not this person").
    var rejectedFaceIDs: [String] = []
    /// Doubt faces the user chose "Skip for now" on.
    var skippedFaceIDs: [String] = []
    /// True once the user saves calibration or confirms/rejects faces via calibration.
    var isCalibrated: Bool = false

    /// Cosine distance threshold (1 - cosineSimilarity).
    /// SFace 128-D calibrated on real multi-pose libraries: Strict 0.43 (cos 0.57) ... Balanced 0.498 (cos 0.50) ... Broad 0.58 (cos 0.42).
    var acceptThreshold: Float {
        Float(0.43 + min(max(sensitivity, 0), 1) * 0.15)
    }

    var doubtUpperThreshold: Float {
        acceptThreshold + 0.065
    }
}

struct DoubtMatch: Identifiable, Hashable, Sendable {
    var id: String { faceID }
    let faceID: String
    let itemID: String
    let faceRect: CGRect
    let distance: Float
    let confidence: Double
    let reason: String
    let isCurrentlyInGroup: Bool
    let competingPersonID: String?
}

struct PersonFaceMember: Identifiable, Hashable, Sendable {
    var id: String { faceID }
    let faceID: String
    let itemID: String
    let faceRect: CGRect
    let distance: Float
    let quality: Float
    let yaw: Float
    let isReference: Bool
    let isConfirmed: Bool
}

struct DetectedFaceSummary: Identifiable, Hashable, Sendable {
    var id: String { faceID }
    let faceID: String
    let itemID: String
    let faceRect: CGRect
    let quality: Float
    let assignedPersonID: String?
}

struct ItemFacePreview: Identifiable, Hashable, Sendable {
    var id: String { faceID }
    let faceID: String
    let itemID: String
    let faceRect: CGRect
    let quality: Float
    let personID: String?
    let personName: String?
    let isConfirmed: Bool
    let isReference: Bool
    let doubtPersonID: String?
    let doubtConfidence: Double?
}

struct Person: Identifiable, Hashable, Sendable {
    let id: String
    var name: String?
    var itemIDs: [String]
    var repItemID: String
    var repRect: CGRect                                 // normalized, origin bottom-left
    var members: [PersonFaceMember] = []
    var doubts: [DoubtMatch] = []
    var calibration: PersonCalibration = PersonCalibration()
    var effectiveAcceptThreshold: Float? = nil
    var modelSummary: String? = nil

    var doubtCount: Int { doubts.count }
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

// MARK: - Core ML Face Identity Embedder (SFace MobileFaceNet INT8)

final class FaceIdentityEmbedder: @unchecked Sendable {
    static let shared = FaceIdentityEmbedder()

    private let lock = NSLock()
    private var cachedModel: MLModel?
    private var loadAttempted = false

    // Standard ArcFace / SFace 5-point reference coordinates inside a 112x112 top-left canvas:
    // [viewer-left eye, viewer-right eye, nose tip, viewer-left mouth corner, viewer-right mouth corner]
    private static let dst5: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963),
        CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041)
    ]
    private static let dst2: [CGPoint] = [dst5[0], dst5[1]]

    private func model() -> MLModel? {
        lock.lock()
        defer { lock.unlock() }
        if loadAttempted { return cachedModel }
        loadAttempted = true
        guard let url = Self.locateModelURL() else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        cachedModel = try? MLModel(contentsOf: url, configuration: config)
        return cachedModel
    }

    private static func locateModelURL() -> URL? {
        if let url = Bundle.main.url(forResource: "SFaceEmbedder", withExtension: "mlmodelc") {
            return url
        }
        if let bundleURL = Bundle.main.url(forResource: "CloudGallery_CloudGallery", withExtension: "bundle"),
           let resourceBundle = Bundle(url: bundleURL),
           let url = resourceBundle.url(forResource: "SFaceEmbedder", withExtension: "mlmodelc") {
            return url
        }
        #if SWIFT_PACKAGE
        if Bundle.main.bundleURL.pathExtension != "app",
           let url = Bundle.module.url(forResource: "SFaceEmbedder", withExtension: "mlmodelc") {
            return url
        }
        #endif
        return nil
    }

    func embedding(in cg: CGImage, face: VNFaceObservation) -> [Float]? {
        guard let model = model() else { return nil }
        guard let aligned = Self.alignFace112(cg: cg, face: face, mirrored: false),
              let v1 = Self.runModel(model: model, aligned: aligned)
        else { return nil }

        // Horizontal-flip Test-Time Augmentation improves pose & lighting consistency.
        if let alignedFlip = Self.alignFace112(cg: cg, face: face, mirrored: true),
           let v2 = Self.runModel(model: model, aligned: alignedFlip),
           v1.count == v2.count {
            var sum = [Float](repeating: 0, count: v1.count)
            for i in 0..<v1.count { sum[i] = v1[i] + v2[i] }
            if let norm = InsightsEngine.l2Normalize(sum) { return norm }
        }
        return v1
    }

    private static func runModel(model: MLModel, aligned: CGImage) -> [Float]? {
        guard let fv = try? MLFeatureValue(
            cgImage: aligned,
            pixelsWide: 112,
            pixelsHigh: 112,
            pixelFormatType: kCVPixelFormatType_32BGRA,
            options: nil
        ),
              let input = try? MLDictionaryFeatureProvider(dictionary: ["face": fv]),
              let out = try? model.prediction(from: input),
              let arr = out.featureValue(for: "embedding")?.multiArrayValue
        else { return nil }

        let count = arr.count
        guard count > 0 else { return nil }
        var vec = [Float](repeating: 0, count: count)
        for i in 0..<count {
            vec[i] = arr[i].floatValue
        }
        return InsightsEngine.l2Normalize(vec)
    }

    private static func regionCenter(_ region: VNFaceLandmarkRegion2D?, size: CGSize) -> CGPoint? {
        guard let region, region.pointCount > 0 else { return nil }
        let pts = region.pointsInImage(imageSize: size)
        var sx: CGFloat = 0, sy: CGFloat = 0
        for i in 0..<region.pointCount {
            sx += pts[i].x
            sy += pts[i].y
        }
        return CGPoint(x: sx / CGFloat(region.pointCount), y: sy / CGFloat(region.pointCount))
    }

    /// Extracts 5 facial landmarks (or 2-eye fallback) in top-left image pixel coordinates.
    /// In Apple Vision, `leftEye` is the viewer's left eye and `rightEye` is the viewer's right eye.
    private static func fivePointsTopLeft(face: VNFaceObservation, size: CGSize) -> [CGPoint]? {
        guard let lm = face.landmarks,
              let leftEyeBL = regionCenter(lm.leftPupil, size: size) ?? regionCenter(lm.leftEye, size: size),
              let rightEyeBL = regionCenter(lm.rightPupil, size: size) ?? regionCenter(lm.rightEye, size: size)
        else { return nil }

        let iod = hypot(rightEyeBL.x - leftEyeBL.x, rightEyeBL.y - leftEyeBL.y)
        guard iod >= 6 else { return nil }

        let h = size.height
        let toTL: (CGPoint) -> CGPoint = { CGPoint(x: $0.x, y: h - $0.y) }
        let p0 = toTL(leftEyeBL)
        let p1 = toTL(rightEyeBL)

        var noseBL: CGPoint?
        if let crest = lm.noseCrest, crest.pointCount > 0 {
            noseBL = crest.pointsInImage(imageSize: size)[crest.pointCount - 1]
        } else if let nose = lm.nose, nose.pointCount > 0 {
            let pts = nose.pointsInImage(imageSize: size)
            var sx: CGFloat = 0, sy: CGFloat = 0
            for i in 0..<nose.pointCount { sx += pts[i].x; sy += pts[i].y }
            noseBL = CGPoint(x: sx / CGFloat(nose.pointCount), y: sy / CGFloat(nose.pointCount))
        }

        var mouthLeftBL: CGPoint?
        var mouthRightBL: CGPoint?
        if let lips = lm.outerLips, lips.pointCount >= 4 {
            let pts = lips.pointsInImage(imageSize: size)
            let ex = rightEyeBL.x - leftEyeBL.x
            let ey = rightEyeBL.y - leftEyeBL.y
            let ux = ex / iod, uy = ey / iod
            var minProj = CGFloat.greatestFiniteMagnitude
            var maxProj = -CGFloat.greatestFiniteMagnitude
            for i in 0..<lips.pointCount {
                let p = pts[i]
                let proj = p.x * ux + p.y * uy
                if proj < minProj { minProj = proj; mouthLeftBL = p }
                if proj > maxProj { maxProj = proj; mouthRightBL = p }
            }
        }

        if let noseBL, let mouthLeftBL, let mouthRightBL {
            return [p0, p1, toTL(noseBL), toTL(mouthLeftBL), toTL(mouthRightBL)]
        }
        return [p0, p1]
    }

    private static func similarityTransform(src: [CGPoint], dst: [CGPoint]) -> CGAffineTransform? {
        let n = src.count
        guard n == dst.count, n >= 2 else { return nil }
        var smx = 0.0, smy = 0.0, dmx = 0.0, dmy = 0.0
        for i in 0..<n {
            smx += Double(src[i].x); smy += Double(src[i].y)
            dmx += Double(dst[i].x); dmy += Double(dst[i].y)
        }
        smx /= Double(n); smy /= Double(n)
        dmx /= Double(n); dmy /= Double(n)

        var numA = 0.0, numB = 0.0, den = 0.0
        for i in 0..<n {
            let sx = Double(src[i].x) - smx
            let sy = Double(src[i].y) - smy
            let dx = Double(dst[i].x) - dmx
            let dy = Double(dst[i].y) - dmy
            den += sx * sx + sy * sy
            numA += sx * dx + sy * dy
            numB += sx * dy - sy * dx
        }
        guard den > 1e-6 else { return nil }
        let a = numA / den
        let b = numB / den
        let tx = dmx - (a * smx - b * smy)
        let ty = dmy - (b * smx + a * smy)
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty)
    }

    private static func alignFace112(cg: CGImage, face: VNFaceObservation, mirrored: Bool) -> CGImage? {
        let size = CGSize(width: cg.width, height: cg.height)
        guard let src = fivePointsTopLeft(face: face, size: size) else { return nil }
        let dst = src.count == 5 ? dst5 : dst2
        guard let t = similarityTransform(src: src, dst: dst) else { return nil }

        guard let ctx = CGContext(
            data: nil,
            width: 112,
            height: 112,
            bitsPerComponent: 8,
            bytesPerRow: 112 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 112, height: 112))

        if mirrored {
            ctx.translateBy(x: 112, y: 0)
            ctx.scaleBy(x: -1, y: 1)
        }
        ctx.translateBy(x: 0, y: 112)
        ctx.scaleBy(x: 1, y: -1)
        ctx.concatenate(t)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        return ctx.makeImage()
    }
}

// MARK: - Engine

/// On-device face recognition & calibration (Vision + SFace Core ML) and place naming (reverse geocoding).
/// Face scanning aligns every detected face with a 5-landmark 2D similarity warp onto a 112x112
/// ArcFace/SFace template, extracts a 128-D L2-normalized identity embedding with flip-TTA, and runs
/// multi-stage prototype + agglomerative identity clustering with per-person calibration and doubt review.
actor InsightsEngine {
    static let shared = InsightsEngine()
    static let currentFaceModelVersion = 3

    private struct FaceAnchor: Codable, Sendable {
        var itemID: String
        var x: Double
        var y: Double
        var w: Double
        var h: Double
    }

    private struct LegacyNameSeed: Codable, Sendable {
        var personID: String?
        var name: String
        var anchorItemID: String?
        var anchorX: Double
        var anchorY: Double
        var anchorW: Double
        var anchorH: Double
        var confirmedAnchors: [FaceAnchor]?
        var referenceAnchors: [FaceAnchor]?
        var rejectedAnchors: [FaceAnchor]?
    }

    private struct Saved: Codable, Sendable {
        var faceModelVersion: Int?
        var faces: [FaceRecord] = []
        var scanned: [String: String] = [:]        // item ID -> version tag when scanned
        var names: [String: String] = [:]          // person ID -> name
        var merges: [String: String] = [:]         // person ID -> person ID it was merged into
        var calibrations: [String: PersonCalibration] = [:]
        var hiddenPersonIDs: [String]? = nil       // person IDs hidden from People
        var legacySeeds: [LegacyNameSeed] = []
        var cells: [String: String] = [:]          // place cell -> place name ("" = nothing found)
    }

    private struct FaceSpaceCache {
        let existingItemIDs: Set<String>
        let rawFaceCount: Int
        let scannedCount: Int
        let metricWeights: [Float]?
        let rawFaces: [FaceRecord]
        let rawFacesByID: [String: FaceRecord]
        let faces: [FaceRecord]
        let facesByID: [String: FaceRecord]
    }

    private var data = Saved()
    private var loaded = false
    private var pendingSaveTask: Task<Void, Never>?
    private var faceSpaceCache: FaceSpaceCache?

    private var hiddenSet: Set<String> {
        Set((data.hiddenPersonIDs ?? []).map { resolveMerge($0) })
    }

    private var fileURL: URL { AppPaths.support.appendingPathComponent("insights.json") }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        if let raw = try? Data(contentsOf: fileURL),
           let s = try? JSONDecoder().decode(Saved.self, from: raw) {
            data = s
        }
        migrateIfNeeded()
    }

    /// Automatically upgrades older face models to v3 once, preserving saved names, confirmed anchors,
    /// reference stars, rejected faces, and sensitivity preferences across the re-scan.
    private func migrateIfNeeded() {
        let version = data.faceModelVersion ?? 1
        guard version < Self.currentFaceModelVersion else { return }
        preservePeopleForRescan()
        data.faceModelVersion = Self.currentFaceModelVersion
        save()
    }

    private func preservePeopleForRescan() {
        let facesByID = Dictionary(data.faces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let allFaces = data.faces

        var personIDs = Set<String>()
        for pid in data.names.keys { personIDs.insert(resolveMerge(pid)) }
        for (pid, cal) in data.calibrations {
            if !cal.confirmedFaceIDs.isEmpty || !cal.referenceFaceIDs.isEmpty || !cal.rejectedFaceIDs.isEmpty {
                personIDs.insert(resolveMerge(pid))
            }
        }

        var seeds = data.legacySeeds
        var preservedNames: [String: String] = [:]
        var preservedCalibrations: [String: PersonCalibration] = [:]

        func makeAnchor(_ f: FaceRecord) -> FaceAnchor {
            FaceAnchor(itemID: f.itemID, x: f.x, y: f.y, w: f.w, h: f.h)
        }

        for pid in personIDs.sorted() {
            let name = data.names[pid]
                ?? data.names.first(where: { resolveMerge($0.key) == pid })?.value
                ?? ""

            var cal = data.calibrations[pid] ?? PersonCalibration()
            for (src, _) in data.merges where resolveMerge(src) == pid {
                if let sub = data.calibrations[src] {
                    cal.referenceFaceIDs.append(contentsOf: sub.referenceFaceIDs)
                    cal.confirmedFaceIDs.append(contentsOf: sub.confirmedFaceIDs)
                    cal.rejectedFaceIDs.append(contentsOf: sub.rejectedFaceIDs)
                }
            }

            let confAnchors = cal.confirmedFaceIDs.compactMap { facesByID[$0] }.map(makeAnchor)
            let refAnchors = cal.referenceFaceIDs.compactMap { facesByID[$0] }.map(makeAnchor)
            let rejAnchors = cal.rejectedFaceIDs.compactMap { facesByID[$0] }.map(makeAnchor)

            let repFace = facesByID[pid]
                ?? cal.referenceFaceIDs.compactMap { facesByID[$0] }.first
                ?? cal.confirmedFaceIDs.compactMap { facesByID[$0] }.first
                ?? allFaces.first(where: { resolveMerge($0.id) == pid })

            guard repFace != nil || !confAnchors.isEmpty || !refAnchors.isEmpty || !rejAnchors.isEmpty else {
                continue
            }

            let primary = repFace.map(makeAnchor) ?? confAnchors.first ?? refAnchors.first
            seeds.append(LegacyNameSeed(
                personID: pid,
                name: name,
                anchorItemID: primary?.itemID,
                anchorX: primary?.x ?? 0,
                anchorY: primary?.y ?? 0,
                anchorW: primary?.w ?? 0,
                anchorH: primary?.h ?? 0,
                confirmedAnchors: confAnchors.isEmpty ? nil : confAnchors,
                referenceAnchors: refAnchors.isEmpty ? nil : refAnchors,
                rejectedAnchors: rejAnchors.isEmpty ? nil : rejAnchors
            ))

            if !name.isEmpty { preservedNames[pid] = name }
            if !cal.confirmedFaceIDs.isEmpty || !cal.referenceFaceIDs.isEmpty || !cal.rejectedFaceIDs.isEmpty || !name.isEmpty {
                var cleanCal = PersonCalibration()
                cleanCal.sensitivity = cal.sensitivity
                cleanCal.includeSideProfiles = cal.includeSideProfiles
                cleanCal.isCalibrated = cal.isCalibrated
                preservedCalibrations[pid] = cleanCal
            }
        }

        data.legacySeeds = seeds
        data.faces = []
        data.scanned = [:]
        data.merges = [:]
        data.names = preservedNames
        data.calibrations = preservedCalibrations
    }

    private func save() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        data.faceModelVersion = Self.currentFaceModelVersion
        if let raw = try? JSONEncoder().encode(data) {
            try? raw.write(to: fileURL, options: .atomic)
        }
    }

    /// Debounced non-blocking persistence so interactive calibration edits never stall the UI or actor.
    private func scheduleSave(delayNs: UInt64 = 450_000_000) {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            await self.writeSnapshotDetached()
        }
    }

    private func writeSnapshotDetached() async {
        var snapshot = data
        snapshot.faceModelVersion = Self.currentFaceModelVersion
        let dest = fileURL
        await Task.detached(priority: .utility) {
            if let raw = try? JSONEncoder().encode(snapshot) {
                try? raw.write(to: dest, options: .atomic)
            }
        }.value
    }

    func reset() {
        data = Saved(faceModelVersion: Self.currentFaceModelVersion)
        loaded = true
        faceSpaceCache = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Clears face detections so every photo is re-scanned with the latest model while preserving saved names and calibration feedback.
    func prepareRescanPreservingNames() {
        ensureLoaded()
        preservePeopleForRescan()
        faceSpaceCache = nil
        save()
    }

    // MARK: - Face Scanning (5-Landmark Aligned SFace Core ML)

    func scanFaces(
        items: [MediaItem],
        image: @escaping @Sendable (MediaItem) async -> CGImage?,
        progress: @Sendable (Int, Int) async -> Void
    ) async {
        ensureLoaded()
        let todo = items.filter { $0.kind == .photo && data.scanned[$0.id] != ($0.versionTag ?? "") }
        guard !todo.isEmpty else { return }

        let total = todo.count
        let batchSize = 4
        var done = 0
        var idx = 0

        while idx < total {
            if Task.isCancelled { break }
            let end = min(idx + batchSize, total)
            let chunk = Array(todo[idx..<end])
            idx = end

            let results = await withTaskGroup(of: (String, String, [FaceRecord]?)?.self) { group -> [(String, String, [FaceRecord]?)] in
                for item in chunk {
                    group.addTask {
                        if Task.isCancelled { return nil }
                        guard let cg = await image(item) else { return (item.id, item.versionTag ?? "", nil) }
                        let faces = Self.detect(in: cg, itemID: item.id)
                        return (item.id, item.versionTag ?? "", faces)
                    }
                }
                var out: [(String, String, [FaceRecord]?)] = []
                out.reserveCapacity(chunk.count)
                for await res in group {
                    if let res { out.append(res) }
                }
                return out
            }

            for (itemID, versionTag, maybeFaces) in results {
                if let newFaces = maybeFaces {
                    data.faces.removeAll { $0.itemID == itemID }
                    data.faces.append(contentsOf: newFaces)
                    applyLegacySeeds(forItemID: itemID, newFaces: newFaces)
                    data.scanned[itemID] = versionTag
                    faceSpaceCache = nil
                }
                done += 1
            }

            if done % 20 < batchSize || done == total {
                await progress(done, total)
            }
            if done % 40 < batchSize || done == total {
                save()
            }
        }
        save()
    }

    private func applyLegacySeeds(forItemID itemID: String, newFaces: [FaceRecord]) {
        guard !data.legacySeeds.isEmpty else { return }

        func matchFace(for anchor: FaceAnchor) -> FaceRecord? {
            guard !newFaces.isEmpty else { return nil }
            let rect = CGRect(x: anchor.x, y: anchor.y, width: anchor.w, height: anchor.h)
            let best = newFaces.max { a, b in
                Self.rectScore(a.paddedRect, rect) < Self.rectScore(b.paddedRect, rect)
            }
            guard let best, Self.rectScore(best.paddedRect, rect) > -0.45 else { return nil }
            return best
        }

        for idx in data.legacySeeds.indices.reversed() {
            var seed = data.legacySeeds[idx]
            let pid = seed.personID ?? ""
            var targetID: String? = pid.isEmpty ? nil : pid

            if seed.anchorItemID == itemID {
                let anchor = FaceAnchor(itemID: itemID, x: seed.anchorX, y: seed.anchorY, w: seed.anchorW, h: seed.anchorH)
                if let matched = matchFace(for: anchor) {
                    let chosenID = targetID ?? matched.id
                    targetID = chosenID
                    seed.personID = chosenID
                    if !seed.name.isEmpty, data.names[chosenID] == nil {
                        data.names[chosenID] = seed.name
                    }
                    var cal = data.calibrations[chosenID] ?? PersonCalibration()
                    if !cal.confirmedFaceIDs.contains(matched.id) {
                        cal.confirmedFaceIDs.append(matched.id)
                    }
                    data.calibrations[chosenID] = cal
                }
                seed.anchorItemID = nil
            }

            if var conf = seed.confirmedAnchors, conf.contains(where: { $0.itemID == itemID }) {
                for a in conf where a.itemID == itemID {
                    if let matched = matchFace(for: a) {
                        let chosenID = targetID ?? matched.id
                        targetID = chosenID
                        seed.personID = chosenID
                        if !seed.name.isEmpty, data.names[chosenID] == nil {
                            data.names[chosenID] = seed.name
                        }
                        var cal = data.calibrations[chosenID] ?? PersonCalibration()
                        if !cal.confirmedFaceIDs.contains(matched.id) {
                            cal.confirmedFaceIDs.append(matched.id)
                        }
                        cal.isCalibrated = true
                        data.calibrations[chosenID] = cal
                    }
                }
                conf.removeAll { $0.itemID == itemID }
                seed.confirmedAnchors = conf.isEmpty ? nil : conf
            }

            if var refs = seed.referenceAnchors, refs.contains(where: { $0.itemID == itemID }) {
                for a in refs where a.itemID == itemID {
                    if let matched = matchFace(for: a) {
                        let chosenID = targetID ?? matched.id
                        targetID = chosenID
                        seed.personID = chosenID
                        var cal = data.calibrations[chosenID] ?? PersonCalibration()
                        if !cal.confirmedFaceIDs.contains(matched.id) {
                            cal.confirmedFaceIDs.append(matched.id)
                        }
                        if !cal.referenceFaceIDs.contains(matched.id) && cal.referenceFaceIDs.count < 8 {
                            cal.referenceFaceIDs.append(matched.id)
                        }
                        cal.isCalibrated = true
                        data.calibrations[chosenID] = cal
                    }
                }
                refs.removeAll { $0.itemID == itemID }
                seed.referenceAnchors = refs.isEmpty ? nil : refs
            }

            if var rej = seed.rejectedAnchors, rej.contains(where: { $0.itemID == itemID }) {
                for a in rej where a.itemID == itemID {
                    if let matched = matchFace(for: a), let chosenID = targetID {
                        var cal = data.calibrations[chosenID] ?? PersonCalibration()
                        if !cal.rejectedFaceIDs.contains(matched.id) {
                            cal.rejectedFaceIDs.append(matched.id)
                        }
                        cal.isCalibrated = true
                        data.calibrations[chosenID] = cal
                    }
                }
                rej.removeAll { $0.itemID == itemID }
                seed.rejectedAnchors = rej.isEmpty ? nil : rej
            }

            let finished = seed.anchorItemID == nil
                && seed.confirmedAnchors == nil
                && seed.referenceAnchors == nil
                && seed.rejectedAnchors == nil
            if finished {
                data.legacySeeds.remove(at: idx)
            } else {
                data.legacySeeds[idx] = seed
            }
        }
    }

    private static func rectScore(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        let interArea = inter.isNull ? 0 : inter.width * inter.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        let iou = unionArea > 0 ? interArea / unionArea : 0
        let dist = hypot(a.midX - b.midX, a.midY - b.midY)
        return iou - dist
    }

    nonisolated private static func detect(in cg: CGImage, itemID: String) -> [FaceRecord] {
        let landmarksReq = VNDetectFaceLandmarksRequest()
        landmarksReq.revision = VNDetectFaceLandmarksRequestRevision3

        let handler = VNImageRequestHandler(cgImage: cg)
        guard (try? handler.perform([landmarksReq])) != nil,
              let faceObs = landmarksReq.results, !faceObs.isEmpty else {
            return []
        }

        let qualityReq = VNDetectFaceCaptureQualityRequest()
        qualityReq.inputFaceObservations = faceObs
        try? handler.perform([qualityReq])
        let observations = qualityReq.results ?? faceObs

        let imgW = CGFloat(cg.width), imgH = CGFloat(cg.height)
        var detected: [FaceRecord] = []

        for face in observations {
            let b = face.boundingBox
            let pixelW = b.width * imgW
            let pixelH = b.height * imgH
            let minPx = Float(min(pixelW, pixelH))
            guard minPx >= 26, b.width > 0.025, b.height > 0.025 else { continue }

            let pad: CGFloat = 0.22
            let padded = CGRect(
                x: b.minX - b.width * pad,
                y: b.minY - b.height * pad,
                width: b.width * (1 + 2 * pad),
                height: b.height * (1 + 2 * pad)
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !padded.isNull, padded.width > 0, padded.height > 0 else { continue }

            guard let embedding = FaceIdentityEmbedder.shared.embedding(in: cg, face: face) else {
                continue
            }

            let yaw = face.yaw?.floatValue ?? 0
            let roll = face.roll?.floatValue ?? 0
            let quality = face.faceCaptureQuality ?? fallbackQuality(minPx: minPx, yaw: yaw)

            detected.append(FaceRecord(
                id: UUID().uuidString,
                itemID: itemID,
                x: padded.minX, y: padded.minY, w: padded.width, h: padded.height,
                tx: b.minX, ty: b.minY, tw: b.width, th: b.height,
                print: nil,
                featureVec: embedding,
                landmarkVec: nil,
                quality: quality,
                yaw: yaw,
                roll: roll,
                minFacePixels: minPx
            ))
        }
        return detected
    }

    nonisolated private static func fallbackQuality(minPx: Float, yaw: Float) -> Float {
        let sizeScore = min(1.0, max(0.15, (minPx - 24) / 110))
        let poseScore = max(0.2, 1.0 - abs(yaw) / 1.4)
        return sizeScore * poseScore
    }

    // MARK: - Distance & Vector Math

    nonisolated static func l2Normalize(_ v: [Float]) -> [Float]? {
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-6, norm.isFinite else { return nil }
        var out = [Float](repeating: 0, count: v.count)
        var divisor = norm
        vDSP_vsdiv(v, 1, &divisor, &out, 1, vDSP_Length(v.count))
        return out
    }

    private static func cosineDot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return -1.0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(n))
        return max(-1.0, min(1.0, dot))
    }

    private static func cosineDistance(_ a: [Float], _ b: [Float]) -> Float {
        max(0, min(2.0, 1.0 - cosineDot(a, b)))
    }

    private static func protoAngleBounds(centroid: [Float], prototypes: [FaceRecord]) -> (minDot: Float, maxSin: Float) {
        var minDot: Float = 1.0
        for p in prototypes {
            guard let pv = p.featureVec else { continue }
            let d = cosineDot(centroid, pv)
            if d < minDot { minDot = d }
        }
        return (minDot, sqrt(max(0, 1.0 - minDot * minDot)))
    }

    private static func fastPrototypeDistance(
        face: FaceRecord,
        centroidFeature: [Float],
        prototypes: [FaceRecord],
        referenceIDs: Set<String>,
        minProtoDot: Float,
        maxProtoSin: Float,
        maxRelevantDist: Float
    ) -> Float? {
        guard let fv = face.featureVec else { return nil }
        let centDot = cosineDot(fv, centroidFeature)
        let centD = max(0, min(2.0, 1.0 - centDot))
        let yawPenalty: Float = abs(face.yaw ?? 0) > 0.72 ? 0.025 : 0
        if centDot < minProtoDot {
            let maxNeighborDot = minProtoDot * centDot + maxProtoSin * sqrt(max(0, 1.0 - centDot * centDot))
            let minProtoCosDist = max(0, min(2.0, 1.0 - maxNeighborDot))
            let lbBlended = 0.48 * centD + 0.52 * minProtoCosDist
            let lb = (referenceIDs.isEmpty ? lbBlended : min(lbBlended, minProtoCosDist + 0.025)) + yawPenalty
            if lb - 1e-4 > maxRelevantDist {
                return nil
            }
        }
        return prototypeDistanceWithCentD(
            face: face,
            fv: fv,
            centD: centD,
            prototypes: prototypes,
            referenceIDs: referenceIDs
        )
    }

    private static func prototypeDistanceWithCentD(
        face: FaceRecord,
        fv: [Float],
        centD: Float,
        prototypes: [FaceRecord],
        referenceIDs: Set<String>
    ) -> Float {
        var bestProto = Float.greatestFiniteMagnitude
        var secondProto = Float.greatestFiniteMagnitude
        var bestRef = Float.greatestFiniteMagnitude
        for p in prototypes {
            guard let pv = p.featureVec else { continue }
            let d = cosineDistance(fv, pv)
            if d < bestProto {
                secondProto = bestProto
                bestProto = d
            } else if d < secondProto {
                secondProto = d
            }
            if referenceIDs.contains(p.id), d < bestRef { bestRef = d }
        }
        let nearest = bestProto < Float.greatestFiniteMagnitude ? bestProto : centD
        let top2 = secondProto < Float.greatestFiniteMagnitude ? (nearest + secondProto) * 0.5 : nearest
        let yawPenalty: Float = abs(face.yaw ?? 0) > 0.72 ? 0.025 : 0
        let blended = 0.48 * centD + 0.32 * nearest + 0.20 * top2 + yawPenalty
        if bestRef < Float.greatestFiniteMagnitude {
            return min(blended, bestRef + 0.025)
        }
        return blended
    }

    private static func weightedCentroid(faces: [FaceRecord], weights: [Float]) -> [Float]? {
        guard let dim = faces.first?.featureVec?.count, dim > 0 else { return nil }
        var sum = [Float](repeating: 0, count: dim)
        var used = 0
        for (i, f) in faces.enumerated() {
            guard let v = f.featureVec, v.count == dim else { continue }
            let w = i < weights.count ? weights[i] : 1.0
            for j in 0..<dim { sum[j] += v[j] * w }
            used += 1
        }
        guard used > 0 else { return nil }
        return l2Normalize(sum)
    }

    private static func faceDistance(_ a: FaceRecord, _ b: FaceRecord) -> Float {
        guard let fa = a.featureVec, let fb = b.featureVec else { return 2.0 }
        let d = cosineDistance(fa, fb)
        let maxYaw = max(abs(a.yaw ?? 0), abs(b.yaw ?? 0))
        return d + (maxYaw > 0.72 ? 0.025 : 0)
    }

    private static func prototypeDistance(
        face: FaceRecord,
        centroidFeature: [Float],
        prototypes: [FaceRecord],
        referenceIDs: Set<String>
    ) -> Float {
        guard let fv = face.featureVec else { return 2.0 }
        let centD = cosineDistance(fv, centroidFeature)
        var bestProto = Float.greatestFiniteMagnitude
        var secondProto = Float.greatestFiniteMagnitude
        var bestRef = Float.greatestFiniteMagnitude
        for p in prototypes {
            guard let pv = p.featureVec else { continue }
            let d = cosineDistance(fv, pv)
            if d < bestProto {
                secondProto = bestProto
                bestProto = d
            } else if d < secondProto {
                secondProto = d
            }
            if referenceIDs.contains(p.id), d < bestRef { bestRef = d }
        }
        let nearest = bestProto < Float.greatestFiniteMagnitude ? bestProto : centD
        let top2 = secondProto < Float.greatestFiniteMagnitude ? (nearest + secondProto) * 0.5 : nearest
        let yawPenalty: Float = abs(face.yaw ?? 0) > 0.72 ? 0.025 : 0
        let blended = 0.48 * centD + 0.32 * nearest + 0.20 * top2 + yawPenalty
        if bestRef < Float.greatestFiniteMagnitude {
            return min(blended, bestRef + 0.025)
        }
        return blended
    }

    private static func confidencePercent(distance: Float, threshold: Float) -> Double {
        // Cosine distance: ~0.12 (88% cosine sim) -> 99%, threshold -> 72%, threshold+0.12 -> 42%.
        let span = max(0.14, threshold - 0.12)
        let norm = Double((distance - 0.12) / span)
        let conf = 0.99 - norm * 0.27
        return min(0.99, max(0.15, conf))
    }

    // MARK: - People Clustering & Doubt Detection

    private func resolveMerge(_ id: String) -> String {
        var cur = id, hops = 0
        while let next = data.merges[cur], hops < 20 { cur = next; hops += 1 }
        return cur
    }

    /// Computes shrinkage Fisher diagonal weights across all calibrated/named people and rejections,
    /// amplifying identity-stable dimensions and suppressing dimensions shared with rejected lookalikes.
    private static func computeCalibratedWeights(
        rawFacesByID: [String: FaceRecord],
        knownSpecs: [(id: String, confirmedIDs: Set<String>, rejectedIDs: Set<String>)]
    ) -> [Float]? {
        let dim = 128
        var withinVar = [Float](repeating: 0, count: dim)
        var withinCount = 0
        var centroids: [(id: String, cent: [Float])] = []
        var betweenVar = [Float](repeating: 0, count: dim)
        var betweenCount = 0

        for spec in knownSpecs {
            let posVecs = spec.confirmedIDs.compactMap { rawFacesByID[$0]?.featureVec }.filter { $0.count == dim }
            guard !posVecs.isEmpty else { continue }
            var sum = [Float](repeating: 0, count: dim)
            for v in posVecs {
                for k in 0..<dim { sum[k] += v[k] }
            }
            guard let cent = l2Normalize(sum) else { continue }
            centroids.append((spec.id, cent))

            if posVecs.count >= 2 {
                for v in posVecs {
                    for k in 0..<dim {
                        let diff = v[k] - cent[k]
                        withinVar[k] += diff * diff
                    }
                    withinCount += 1
                }
            }

            // Hard rejected impostors teach the metric which dimensions confuse this person with others.
            for rid in spec.rejectedIDs {
                guard let rv = rawFacesByID[rid]?.featureVec, rv.count == dim else { continue }
                let d = cosineDistance(rv, cent)
                if d < 0.66 {
                    let w: Float = d < 0.52 ? 1.5 : 1.0
                    for k in 0..<dim {
                        let diff = rv[k] - cent[k]
                        betweenVar[k] += diff * diff * w
                    }
                    betweenCount += 1
                }
            }
        }

        // Cross-person distinct centroid pairs also teach between-person separation.
        if centroids.count >= 2 {
            for i in 0..<(centroids.count - 1) {
                for j in (i + 1)..<centroids.count {
                    let d = cosineDistance(centroids[i].cent, centroids[j].cent)
                    if d < 0.78 {
                        for k in 0..<dim {
                            let diff = centroids[i].cent[k] - centroids[j].cent[k]
                            betweenVar[k] += diff * diff
                        }
                        betweenCount += 1
                    }
                }
            }
        }

        guard withinCount >= 3, betweenCount >= 2 else { return nil }
        let alpha = Float(betweenCount) / Float(betweenCount + 36)
        guard alpha > 0.03 else { return nil }

        let wDen = Float(withinCount)
        let bDen = Float(betweenCount)
        let reg: Float = 0.0025
        var weights = [Float](repeating: 1.0, count: dim)
        var sumSq: Float = 0
        for k in 0..<dim {
            let vw = withinVar[k] / wDen
            let vb = betweenVar[k] / bDen
            let rawW = sqrt((vb + reg) / (vw + reg))
            let shrunk = (1.0 - alpha) * 1.0 + alpha * rawW
            let clamped = min(1.48, max(0.72, shrunk))
            weights[k] = clamped
            sumSq += clamped * clamped
        }
        let rms = sqrt(sumSq / Float(dim))
        guard rms > 1e-6 else { return nil }
        for k in 0..<dim { weights[k] /= rms }
        return weights
    }

    /// Selects up to `limit` diverse prototypes: all reference stars first, then greedy farthest-point sampling
    /// across confirmed faces so side angles, expressions, glasses, and ages are always represented.
    private static func selectDiversePrototypes(
        from anchorFaces: [FaceRecord],
        refSet: Set<String>,
        confirmedSet: Set<String>,
        limit: Int = 16
    ) -> [FaceRecord] {
        guard anchorFaces.count > limit else { return anchorFaces }

        var picked: [FaceRecord] = anchorFaces
            .filter { refSet.contains($0.id) }
            .sorted { ($0.quality ?? 0) > ($1.quality ?? 0) }
        if picked.count >= limit { return Array(picked.prefix(limit)) }

        var pickedIDs = Set(picked.map(\.id))
        let pool = anchorFaces.filter { !pickedIDs.contains($0.id) }
        guard !pool.isEmpty else { return picked }

        if picked.isEmpty {
            let first = pool.max {
                let ca = confirmedSet.contains($0.id), cb = confirmedSet.contains($1.id)
                if ca != cb { return !ca }
                return ($0.quality ?? 0) < ($1.quality ?? 0)
            }!
            picked.append(first)
            pickedIDs.insert(first.id)
        }

        while picked.count < limit {
            var bestCandidate: FaceRecord?
            var bestScore: Float = -1
            for cand in pool where !pickedIDs.contains(cand.id) {
                guard let cv = cand.featureVec else { continue }
                var minDist = Float.greatestFiniteMagnitude
                for p in picked {
                    guard let pv = p.featureVec else { continue }
                    let d = cosineDistance(cv, pv)
                    if d < minDist { minDist = d }
                }
                let q = cand.quality ?? 0.3
                // Prefer clear diverse faces, while still allowing lower-detail poses when unique.
                let qualFactor = 0.72 + 0.28 * min(1.0, q / 0.35)
                let confBoost: Float = confirmedSet.contains(cand.id) ? 1.15 : 1.0
                let score = minDist * qualFactor * confBoost
                if score > bestScore {
                    bestScore = score
                    bestCandidate = cand
                }
            }
            guard let chosen = bestCandidate else { break }
            picked.append(chosen)
            pickedIDs.insert(chosen.id)
        }
        return picked
    }

    /// Learns a discriminative centroid via hard-positive weighting + Rocchio negative-margin push away
    /// from rejected lookalikes, guarding against hurting positive coherence.
    private static func trainDiscriminativeCentroid(
        anchorFaces: [FaceRecord],
        refSet: Set<String>,
        confirmedSet: Set<String>,
        rejectedFaces: [FaceRecord]
    ) -> [Float]? {
        let baseWeights: [Float] = anchorFaces.map {
            refSet.contains($0.id) ? 2.0 : (confirmedSet.contains($0.id) ? 1.2 : 1.0)
        }
        guard let initialCent = weightedCentroid(faces: anchorFaces, weights: baseWeights) else { return nil }

        // Boost underrepresented / harder confirmed poses so 90 similar selfies don't drown out tough angles.
        let hardPosWeights: [Float] = anchorFaces.map { f in
            let base: Float = refSet.contains(f.id) ? 2.0 : (confirmedSet.contains(f.id) ? 1.2 : 1.0)
            guard let fv = f.featureVec, confirmedSet.contains(f.id) else { return base }
            let d = cosineDistance(fv, initialCent)
            let hardBoost: Float = d > 0.22 ? min(0.95, (d - 0.22) * 3.0) : 0
            return base + hardBoost
        }
        guard var mu = weightedCentroid(faces: anchorFaces, weights: hardPosWeights) else { return initialCent }

        let posVecs = anchorFaces.filter { confirmedSet.contains($0.id) }.compactMap(\.featureVec)
        guard !rejectedFaces.isEmpty, !posVecs.isEmpty else { return mu }

        func meanPosSim(_ c: [Float]) -> Float {
            var total: Float = 0
            for v in posVecs { total += 1.0 - cosineDistance(v, c) }
            return total / Float(posVecs.count)
        }

        let baselineSim = meanPosSim(mu)
        let dim = mu.count
        for _ in 0..<4 {
            var next = mu
            var pushed = false
            for r in rejectedFaces {
                guard let rv = r.featureVec, rv.count == dim else { continue }
                let d = cosineDistance(rv, mu)
                if d < 0.58 {
                    let step = 0.18 * (0.58 - d)
                    for k in 0..<dim { next[k] -= step * rv[k] }
                    pushed = true
                }
            }
            guard pushed, let normalized = l2Normalize(next) else { break }
            // Accept negative-margin rotation only if average confirmed similarity remains tightly anchored.
            if meanPosSim(normalized) >= baselineSim - 0.008 {
                mu = normalized
            } else {
                break
            }
        }
        return mu
    }

    private struct KnownSpec {
        let id: String
        var cal: PersonCalibration
        var refSet: Set<String>
        var confirmedSet: Set<String>
        var rejectedSet: Set<String>
    }

    private struct FaceSpace {
        let rawFaces: [FaceRecord]
        let rawFacesByID: [String: FaceRecord]
        let faces: [FaceRecord]
        let facesByID: [String: FaceRecord]
        let knownSpecs: [KnownSpec]
        let metricWeights: [Float]?
    }

    private struct KnownModel {
        let id: String
        var cal: PersonCalibration
        var refSet: Set<String>
        var confirmedSet: Set<String>
        var rejectedSet: Set<String>
        var skippedSet: Set<String>
        var anchors: [FaceRecord]
        var rejectedFaces: [FaceRecord]
        var centroidF: [Float]
        var minProtoDot: Float
        var maxProtoSin: Float
        var effectiveAccept: Float
        var effectiveDoubtUpper: Float
        var summary: String?
    }

    private func prepareFaceSpace(
        existingItemIDs: Set<String>,
        overridePersonID: String? = nil,
        overrideCal: PersonCalibration? = nil
    ) -> FaceSpace? {
        let rawFaces: [FaceRecord]
        let rawFacesByID: [String: FaceRecord]
        if let cached = faceSpaceCache,
           cached.rawFaceCount == data.faces.count,
           cached.scannedCount == data.scanned.count,
           cached.existingItemIDs == existingItemIDs {
            rawFaces = cached.rawFaces
            rawFacesByID = cached.rawFacesByID
        } else {
            let filtered = data.faces.filter { existingItemIDs.contains($0.itemID) && ($0.featureVec?.count ?? 0) == 128 }
            guard !filtered.isEmpty else { return nil }
            rawFaces = filtered
            rawFacesByID = Dictionary(filtered.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
        guard !rawFaces.isEmpty else { return nil }

        let overridePID = overridePersonID.map { resolveMerge($0) }
        var knownIDs = Set<String>()
        for id in data.names.keys { knownIDs.insert(resolveMerge(id)) }
        for (id, cal) in data.calibrations where cal.isCalibrated || !cal.referenceFaceIDs.isEmpty || !cal.confirmedFaceIDs.isEmpty {
            knownIDs.insert(resolveMerge(id))
        }
        if let overridePID, overrideCal != nil {
            knownIDs.insert(overridePID)
        }

        // Gather calibration specs first so we can fit the global shrinkage Fisher metric.
        var knownSpecs: [KnownSpec] = []
        knownSpecs.reserveCapacity(knownIDs.count)
        for pid in knownIDs.sorted() {
            var cal = (pid == overridePID ? overrideCal : nil) ?? data.calibrations[pid] ?? PersonCalibration()
            for (src, _) in data.merges where resolveMerge(src) == pid {
                if let sub = data.calibrations[src] {
                    cal.referenceFaceIDs.append(contentsOf: sub.referenceFaceIDs)
                    cal.confirmedFaceIDs.append(contentsOf: sub.confirmedFaceIDs)
                    cal.rejectedFaceIDs.append(contentsOf: sub.rejectedFaceIDs)
                }
            }
            let refSet = Set(cal.referenceFaceIDs.filter { rawFacesByID[$0] != nil })
            let rejectedSet = Set(cal.rejectedFaceIDs)
            var confirmedSet = Set(cal.confirmedFaceIDs.filter { rawFacesByID[$0] != nil }).union(refSet)
            confirmedSet.subtract(rejectedSet)
            knownSpecs.append(KnownSpec(id: pid, cal: cal, refSet: refSet, confirmedSet: confirmedSet, rejectedSet: rejectedSet))
        }

        let metricWeights = Self.computeCalibratedWeights(
            rawFacesByID: rawFacesByID,
            knownSpecs: knownSpecs.map { ($0.id, $0.confirmedSet, $0.rejectedSet) }
        )

        // Apply learned diagonal metric in-memory only (persisted FaceRecords remain canonical 128-D SFace vectors).
        let faces: [FaceRecord]
        let facesByID: [String: FaceRecord]
        if let cached = faceSpaceCache,
           cached.rawFaceCount == data.faces.count,
           cached.scannedCount == data.scanned.count,
           cached.existingItemIDs == existingItemIDs,
           cached.metricWeights == metricWeights {
            faces = cached.faces
            facesByID = cached.facesByID
        } else {
            if let w = metricWeights {
                var projected = [FaceRecord]()
                projected.reserveCapacity(rawFaces.count)
                var proj = [Float](repeating: 0, count: 128)
                for f in rawFaces {
                    guard let fv = f.featureVec, fv.count == 128 else {
                        projected.append(f)
                        continue
                    }
                    var copy = f
                    vDSP_vmul(fv, 1, w, 1, &proj, 1, 128)
                    copy.featureVec = Self.l2Normalize(proj) ?? fv
                    projected.append(copy)
                }
                faces = projected
            } else {
                faces = rawFaces
            }
            facesByID = Dictionary(faces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            faceSpaceCache = FaceSpaceCache(
                existingItemIDs: existingItemIDs,
                rawFaceCount: data.faces.count,
                scannedCount: data.scanned.count,
                metricWeights: metricWeights,
                rawFaces: rawFaces,
                rawFacesByID: rawFacesByID,
                faces: faces,
                facesByID: facesByID
            )
        }

        return FaceSpace(
            rawFaces: rawFaces,
            rawFacesByID: rawFacesByID,
            faces: faces,
            facesByID: facesByID,
            knownSpecs: knownSpecs,
            metricWeights: metricWeights
        )
    }

    private func buildKnownModels(from space: FaceSpace) -> (models: [KnownModel], claimedByKnown: Set<String>) {
        let faces = space.faces
        let facesByID = space.facesByID
        var knownModels: [KnownModel] = []
        knownModels.reserveCapacity(space.knownSpecs.count)
        var claimedByKnown = Set<String>()

        for spec in space.knownSpecs {
            let pid = spec.id
            let cal = spec.cal
            let refSet = spec.refSet
            let rejectedSet = spec.rejectedSet
            let confirmedSet = spec.confirmedSet

            var anchorFaces: [FaceRecord] = confirmedSet.compactMap { facesByID[$0] }
            if confirmedSet.count < 3, let rootFace = facesByID[pid], !rejectedSet.contains(pid), !confirmedSet.contains(pid) {
                anchorFaces.append(rootFace)
            }
            guard !anchorFaces.isEmpty else { continue }

            // Expand single-anchor seeds with clear high-confidence neighbors to prevent drift.
            if confirmedSet.count <= 1, let root = (facesByID[pid].flatMap { !rejectedSet.contains($0.id) ? $0 : nil }) ?? anchorFaces.first {
                let existingAnchorIDs = Set(anchorFaces.map(\.id))
                let extra = faces.filter { f in
                    !existingAnchorIDs.contains(f.id) && !rejectedSet.contains(f.id)
                    && (f.quality ?? 0.5) >= 0.16 && abs(f.yaw ?? 0) < 0.55
                    && Self.faceDistance(f, root) <= 0.36
                }
                .sorted { Self.faceDistance($0, root) < Self.faceDistance($1, root) }
                .prefix(6)
                anchorFaces.append(contentsOf: extra)
            }

            let rejectedFaces = cal.rejectedFaceIDs.compactMap { facesByID[$0] }
            guard let centF = Self.trainDiscriminativeCentroid(
                anchorFaces: anchorFaces,
                refSet: refSet,
                confirmedSet: confirmedSet,
                rejectedFaces: rejectedFaces
            ) else { continue }

            let prototypes = Self.selectDiversePrototypes(
                from: anchorFaces,
                refSet: refSet,
                confirmedSet: confirmedSet,
                limit: 16
            )
            let (minProtoDot, maxProtoSin) = Self.protoAngleBounds(centroid: centF, prototypes: prototypes)

            // Leave-One-Out adaptive boundary tuning around the user's sensitivity slider.
            let baseAccept = cal.acceptThreshold
            var effectiveAccept = baseAccept
            var minNegDist = Float.greatestFiniteMagnitude
            if !rejectedFaces.isEmpty {
                for r in rejectedFaces {
                    let rd = Self.prototypeDistance(
                        face: r,
                        centroidFeature: centF,
                        prototypes: prototypes,
                        referenceIDs: []
                    )
                    if rd < minNegDist { minNegDist = rd }
                }
            }

            var posP88: Float = baseAccept
            let confAnchorFaces = anchorFaces.filter { confirmedSet.contains($0.id) }
            if confAnchorFaces.count >= 2 {
                var posDists: [Float] = []
                posDists.reserveCapacity(confAnchorFaces.count)
                for f in confAnchorFaces {
                    let otherProtos = prototypes.filter { $0.id != f.id }
                    let d = Self.prototypeDistance(
                        face: f,
                        centroidFeature: centF,
                        prototypes: otherProtos.isEmpty ? prototypes : otherProtos,
                        referenceIDs: refSet.subtracting([f.id])
                    )
                    posDists.append(d)
                }
                posDists.sort()
                let p88Idx = min(posDists.count - 1, Int(Float(posDists.count - 1) * 0.88))
                posP88 = posDists[p88Idx]

                let calibStrength = min(1.0, Float(confAnchorFaces.count + rejectedFaces.count) / 8.0)
                if confAnchorFaces.count >= 3 && posP88 > baseAccept - 0.01 && minNegDist > posP88 + 0.045 {
                    let expandedTarget = min(baseAccept + 0.06, posP88 + 0.02)
                    effectiveAccept = baseAccept * (1.0 - calibStrength) + expandedTarget * calibStrength
                }
            }

            if minNegDist < baseAccept + 0.055 {
                let safeCeiling = max(0.36, minNegDist - 0.018)
                let floorBound = min(posP88 + 0.005, max(0.36, baseAccept - 0.07))
                effectiveAccept = max(min(effectiveAccept, safeCeiling), floorBound)
            }

            let effectiveDoubtUpper: Float
            if minNegDist < Float.greatestFiniteMagnitude {
                effectiveDoubtUpper = min(effectiveAccept + 0.065, max(effectiveAccept + 0.025, minNegDist - 0.006))
            } else {
                effectiveDoubtUpper = effectiveAccept + 0.065
            }

            var summaryParts: [String] = []
            if !confAnchorFaces.isEmpty { summaryParts.append("\(confAnchorFaces.count) confirmed") }
            if !rejectedFaces.isEmpty { summaryParts.append("\(rejectedFaces.count) rejected") }
            summaryParts.append("\(prototypes.count) prototypes")
            if space.metricWeights != nil { summaryParts.append("metric adapted") }
            let boundaryPct = Int(((1.0 - effectiveAccept) * 100).rounded())
            summaryParts.append("match gate \(boundaryPct)%")
            let summary = cal.isCalibrated ? summaryParts.joined(separator: " • ") : nil

            knownModels.append(KnownModel(
                id: pid,
                cal: cal,
                refSet: refSet,
                confirmedSet: confirmedSet,
                rejectedSet: rejectedSet,
                skippedSet: Set(cal.skippedFaceIDs),
                anchors: prototypes,
                rejectedFaces: rejectedFaces,
                centroidF: centF,
                minProtoDot: minProtoDot,
                maxProtoSin: maxProtoSin,
                effectiveAccept: effectiveAccept,
                effectiveDoubtUpper: effectiveDoubtUpper,
                summary: summary
            ))
            claimedByKnown.formUnion(confirmedSet)
        }

        return (knownModels, claimedByKnown)
    }

    private static func applyNegativeRepulsion(
        baseDistance: Float,
        face: FaceRecord,
        rejectedFaces: [FaceRecord],
        positiveAnchors: [FaceRecord]
    ) -> Float {
        guard !rejectedFaces.isEmpty else { return baseDistance }
        var d = baseDistance
        var minRej = Float.greatestFiniteMagnitude
        for r in rejectedFaces {
            let rd = faceDistance(face, r)
            if rd < minRej { minRej = rd }
        }
        if minRej < d + 0.05, minRej < 0.56 {
            let hinge = min(d + 0.05, 0.56) - minRej
            d += hinge * 1.45
            if let fv = face.featureVec {
                var bestPosProto = Float.greatestFiniteMagnitude
                for p in positiveAnchors {
                    guard let pv = p.featureVec else { continue }
                    let pd = cosineDistance(fv, pv)
                    if pd < bestPosProto { bestPosProto = pd }
                }
                if bestPosProto < Float.greatestFiniteMagnitude, minRej + 0.015 < bestPosProto {
                    d += 0.08
                }
            }
        }
        return d
    }

    private static func makePerson(
        model: KnownModel,
        members rawMembers: [(face: FaceRecord, dist: Float)],
        doubts rawDoubts: [DoubtMatch],
        name: String?
    ) -> Person {
        var bestPerItem: [String: (face: FaceRecord, dist: Float)] = [:]
        for m in rawMembers {
            if let existing = bestPerItem[m.face.itemID], existing.dist <= m.dist { continue }
            bestPerItem[m.face.itemID] = m
        }
        let deduped = Array(bestPerItem.values)
        let itemIDs = deduped.map(\.face.itemID)
        let rep = deduped.map(\.face).max {
            let sa = ($0.quality ?? 0.4) * Float($0.w * $0.h)
            let sb = ($1.quality ?? 0.4) * Float($1.w * $1.h)
            return sa < sb
        } ?? model.anchors.first!

        let memberModels = rawMembers.map { entry in
            PersonFaceMember(
                faceID: entry.face.id,
                itemID: entry.face.itemID,
                faceRect: entry.face.paddedRect,
                distance: entry.dist,
                quality: entry.face.quality ?? 0.5,
                yaw: entry.face.yaw ?? 0,
                isReference: model.refSet.contains(entry.face.id),
                isConfirmed: model.confirmedSet.contains(entry.face.id)
            )
        }.sorted {
            if $0.isReference != $1.isReference { return $0.isReference }
            if $0.isConfirmed != $1.isConfirmed { return $0.isConfirmed }
            return $0.distance < $1.distance
        }

        let doubts = rawDoubts.sorted { $0.distance < $1.distance }

        return Person(
            id: model.id,
            name: name,
            itemIDs: itemIDs,
            repItemID: rep.itemID,
            repRect: rep.paddedRect,
            members: memberModels,
            doubts: doubts,
            calibration: model.cal,
            effectiveAcceptThreshold: model.effectiveAccept,
            modelSummary: model.summary
        )
    }

    /// Fast single-person recalibration while calibrating: reuses cached face embeddings & Fisher metric,
    /// avoids Phase 2 unknown-face clustering, and uses exact hypersphere lower bounds so live edits
    /// and sensitivity slider ticks complete in a few milliseconds.
    private func recalibratePerson(
        _ personID: String,
        existingItemIDs: Set<String>,
        overrideCalibration: PersonCalibration? = nil
    ) -> Person? {
        ensureLoaded()
        let pid = resolveMerge(personID)
        guard let space = prepareFaceSpace(
            existingItemIDs: existingItemIDs,
            overridePersonID: overrideCalibration != nil ? pid : nil,
            overrideCal: overrideCalibration
        ) else { return nil }

        var (knownModels, claimedByKnown) = buildKnownModels(from: space)
        guard let targetIdx = knownModels.firstIndex(where: { $0.id == pid }) else { return nil }
        let targetModel = knownModels[targetIdx]

        var targetMembers: [(face: FaceRecord, dist: Float)] = []
        var targetDoubts: [DoubtMatch] = []

        for model in knownModels {
            if model.id == targetModel.id {
                for fid in model.confirmedSet {
                    if let f = space.facesByID[fid] {
                        let d = Self.prototypeDistance(
                            face: f,
                            centroidFeature: model.centroidF,
                            prototypes: model.anchors,
                            referenceIDs: model.refSet
                        )
                        targetMembers.append((f, min(d, 0.22)))
                    }
                }
                if model.confirmedSet.isEmpty,
                   let root = space.facesByID[model.id],
                   !model.rejectedSet.contains(model.id) {
                    claimedByKnown.insert(root.id)
                    targetMembers.append((root, 0.16))
                }
            } else if model.confirmedSet.isEmpty,
                      let root = space.facesByID[model.id],
                      !model.rejectedSet.contains(model.id) {
                claimedByKnown.insert(root.id)
            }
        }

        for face in space.faces where !claimedByKnown.contains(face.id) {
            guard !targetModel.rejectedSet.contains(face.id) else { continue }
            guard let rawDist = Self.fastPrototypeDistance(
                face: face,
                centroidFeature: targetModel.centroidF,
                prototypes: targetModel.anchors,
                referenceIDs: targetModel.refSet,
                minProtoDot: targetModel.minProtoDot,
                maxProtoSin: targetModel.maxProtoSin,
                maxRelevantDist: targetModel.effectiveDoubtUpper
            ) else { continue }

            let d = Self.applyNegativeRepulsion(
                baseDistance: rawDist,
                face: face,
                rejectedFaces: targetModel.rejectedFaces,
                positiveAnchors: targetModel.anchors
            )
            guard d <= targetModel.effectiveDoubtUpper else { continue }

            // Check only other known models capable of beating or competing within 0.045 of `d`.
            let otherCutoff = d + 0.045
            var betterCount = 0
            var bestOther: (idx: Int, dist: Float)?
            var closestAtOrAboveTarget: (idx: Int, dist: Float)?

            for (oi, om) in knownModels.enumerated() where oi != targetIdx {
                guard !om.rejectedSet.contains(face.id) else { continue }
                guard let omRaw = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: om.centroidF,
                    prototypes: om.anchors,
                    referenceIDs: om.refSet,
                    minProtoDot: om.minProtoDot,
                    maxProtoSin: om.maxProtoSin,
                    maxRelevantDist: otherCutoff
                ) else { continue }

                let od = Self.applyNegativeRepulsion(
                    baseDistance: omRaw,
                    face: face,
                    rejectedFaces: om.rejectedFaces,
                    positiveAnchors: om.anchors
                )
                guard od <= otherCutoff else { continue }

                let omBeats = od < d || (od == d && oi < targetIdx)
                if omBeats {
                    betterCount += 1
                    if bestOther == nil || od < bestOther!.dist || (od == bestOther!.dist && oi < bestOther!.idx) {
                        bestOther = (oi, od)
                    }
                    if betterCount >= 2 { break }
                } else if betterCount == 0 {
                    if closestAtOrAboveTarget == nil || od < closestAtOrAboveTarget!.dist || (od == closestAtOrAboveTarget!.dist && oi < closestAtOrAboveTarget!.idx) {
                        closestAtOrAboveTarget = (oi, od)
                    }
                }
            }

            if betterCount >= 2 { continue }

            let yaw = abs(face.yaw ?? 0)
            let quality = face.quality ?? 0.5
            let minPx = face.minFacePixels ?? 40

            if betterCount == 0 {
                let second = closestAtOrAboveTarget
                let marginToSecond = (second?.dist ?? 2.0) - d
                let acceptT = targetModel.effectiveAccept
                let poseBlocked = !targetModel.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
                let competingID: String? = (second != nil && marginToSecond < 0.045) ? knownModels[second!.idx].id : nil

                if !poseBlocked && d <= acceptT {
                    targetMembers.append((face, d))
                    let borderline = d > acceptT - 0.032 || competingID != nil || quality < 0.14 || minPx < 30
                    if borderline && !targetModel.skippedSet.contains(face.id) {
                        targetDoubts.append(DoubtMatch(
                            faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                            distance: d,
                            confidence: Self.confidencePercent(distance: d, threshold: acceptT),
                            reason: Self.doubtReason(
                                distance: d, threshold: acceptT,
                                yaw: yaw, quality: quality, minPx: minPx,
                                competingName: competingID.flatMap { data.names[$0] },
                                inGroup: true
                            ),
                            isCurrentlyInGroup: true, competingPersonID: competingID
                        ))
                    }
                } else if !targetModel.skippedSet.contains(face.id) {
                    targetDoubts.append(DoubtMatch(
                        faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                        distance: d,
                        confidence: Self.confidencePercent(distance: d, threshold: acceptT),
                        reason: Self.doubtReason(
                            distance: d, threshold: acceptT,
                            yaw: yaw, quality: quality, minPx: minPx,
                            competingName: competingID.flatMap { data.names[$0] },
                            inGroup: false
                        ),
                        isCurrentlyInGroup: false, competingPersonID: competingID
                    ))
                }
            } else if let bestOther {
                let m1 = knownModels[bestOther.idx]
                let poseBlocked1 = !m1.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
                if !(!poseBlocked1 && bestOther.dist <= m1.effectiveAccept),
                   bestOther.dist > m1.effectiveAccept,
                   !targetModel.skippedSet.contains(face.id) {
                    targetDoubts.append(DoubtMatch(
                        faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                        distance: d,
                        confidence: Self.confidencePercent(distance: d, threshold: targetModel.effectiveAccept),
                        reason: Self.doubtReason(
                            distance: d, threshold: targetModel.effectiveAccept,
                            yaw: yaw, quality: quality, minPx: minPx,
                            competingName: data.names[m1.id],
                            inGroup: false
                        ),
                        isCurrentlyInGroup: false, competingPersonID: m1.id
                    ))
                }
            }
        }

        return Self.makePerson(
            model: targetModel,
            members: targetMembers,
            doubts: targetDoubts,
            name: data.names[targetModel.id]
        )
    }

    func people(existingItemIDs: Set<String>) -> [Person] {
        peoplePartitioned(existingItemIDs: existingItemIDs).visible
    }

    func peoplePartitioned(existingItemIDs: Set<String>) -> (visible: [Person], hidden: [Person]) {
        ensureLoaded()
        guard let space = prepareFaceSpace(existingItemIDs: existingItemIDs) else { return ([], []) }
        let faces = space.faces
        let facesByID = space.facesByID

        var (knownModels, claimedByKnown) = buildKnownModels(from: space)

        var knownMembers: [String: [(face: FaceRecord, dist: Float)]] = [:]
        var knownDoubts: [String: [DoubtMatch]] = [:]

        for model in knownModels {
            for fid in model.confirmedSet {
                if let f = facesByID[fid] {
                    let d = Self.prototypeDistance(
                        face: f,
                        centroidFeature: model.centroidF,
                        prototypes: model.anchors,
                        referenceIDs: model.refSet
                    )
                    knownMembers[model.id, default: []].append((f, min(d, 0.22)))
                }
            }
            if model.confirmedSet.isEmpty, let root = facesByID[model.id], !model.rejectedSet.contains(model.id) {
                claimedByKnown.insert(root.id)
                knownMembers[model.id, default: []].append((root, 0.16))
            }
        }

        // Phase 1: Match remaining faces against known people.
        let globalMaxDoubtUpper = knownModels.map(\.effectiveDoubtUpper).max() ?? 0.65
        let phase1Cutoff = globalMaxDoubtUpper + 0.045
        var remainingFaces: [FaceRecord] = []
        remainingFaces.reserveCapacity(faces.count)
        for face in faces where !claimedByKnown.contains(face.id) {
            var scores: [(idx: Int, dist: Float)] = []
            for (idx, model) in knownModels.enumerated() {
                guard !model.rejectedSet.contains(face.id) else { continue }
                guard let rawD = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: model.centroidF,
                    prototypes: model.anchors,
                    referenceIDs: model.refSet,
                    minProtoDot: model.minProtoDot,
                    maxProtoSin: model.maxProtoSin,
                    maxRelevantDist: phase1Cutoff
                ) else { continue }
                let d = Self.applyNegativeRepulsion(
                    baseDistance: rawD,
                    face: face,
                    rejectedFaces: model.rejectedFaces,
                    positiveAnchors: model.anchors
                )
                scores.append((idx, d))
            }
            scores.sort { $0.dist < $1.dist }

            guard let best = scores.first else {
                remainingFaces.append(face)
                continue
            }

            let model = knownModels[best.idx]
            let second = scores.dropFirst().first
            let marginToSecond = (second?.dist ?? 2.0) - best.dist
            let yaw = abs(face.yaw ?? 0)
            let quality = face.quality ?? 0.5
            let minPx = face.minFacePixels ?? 40
            let acceptT = model.effectiveAccept
            let doubtT = model.effectiveDoubtUpper

            let poseBlocked = !model.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
            let competingID: String? = (second != nil && marginToSecond < 0.045) ? knownModels[second!.idx].id : nil

            if !poseBlocked && best.dist <= acceptT {
                knownMembers[model.id, default: []].append((face, best.dist))
                let borderline = best.dist > acceptT - 0.032 || competingID != nil || quality < 0.14 || minPx < 30
                if borderline && !model.skippedSet.contains(face.id) {
                    let reason = Self.doubtReason(distance: best.dist, threshold: acceptT,
                                                  yaw: yaw, quality: quality, minPx: minPx,
                                                  competingName: competingID.flatMap { data.names[$0] },
                                                  inGroup: true)
                    knownDoubts[model.id, default: []].append(DoubtMatch(
                        faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                        distance: best.dist,
                        confidence: Self.confidencePercent(distance: best.dist, threshold: acceptT),
                        reason: reason, isCurrentlyInGroup: true, competingPersonID: competingID
                    ))
                }
            } else {
                remainingFaces.append(face)
                if best.dist <= doubtT && !model.skippedSet.contains(face.id) {
                    let reason = Self.doubtReason(distance: best.dist, threshold: acceptT,
                                                  yaw: yaw, quality: quality, minPx: minPx,
                                                  competingName: competingID.flatMap { data.names[$0] },
                                                  inGroup: false)
                    knownDoubts[model.id, default: []].append(DoubtMatch(
                        faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                        distance: best.dist,
                        confidence: Self.confidencePercent(distance: best.dist, threshold: acceptT),
                        reason: reason, isCurrentlyInGroup: false, competingPersonID: competingID
                    ))
                }
                if let second, second.dist <= knownModels[second.idx].effectiveDoubtUpper {
                    let m2 = knownModels[second.idx]
                    if !m2.skippedSet.contains(face.id) && best.dist > acceptT {
                        knownDoubts[m2.id, default: []].append(DoubtMatch(
                            faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                            distance: second.dist,
                            confidence: Self.confidencePercent(distance: second.dist, threshold: m2.effectiveAccept),
                            reason: Self.doubtReason(distance: second.dist, threshold: m2.effectiveAccept,
                                                     yaw: yaw, quality: quality, minPx: minPx,
                                                     competingName: data.names[model.id],
                                                     inGroup: false),
                            isCurrentlyInGroup: false, competingPersonID: model.id
                        ))
                    }
                }
            }
        }

        // Phase 2: Two-stage clustering for remaining unknown faces:
        //   Stage 2a: Quality-first tight core seeding (prevents chaining).
        //   Stage 2b: Agglomerative merge of compatible clusters (unifies smiling/lighting variants).
        //   Stage 2c: Final centroid reassignment & doubt surfacing.
        let sortedUnknown = remainingFaces.sorted { a, b in
            let qa = (a.quality ?? 0.4) - abs(a.yaw ?? 0) * 0.30 + min(1.0, (a.minFacePixels ?? 40) / 120) * 0.22
            let qb = (b.quality ?? 0.4) - abs(b.yaw ?? 0) * 0.30 + min(1.0, (b.minFacePixels ?? 40) / 120) * 0.22
            if qa != qb { return qa > qb }
            return a.id < b.id
        }

        struct UnknownCluster {
            var members: [(face: FaceRecord, dist: Float)]
            var prototypes: [FaceRecord]
            var centroidF: [Float]
            var minProtoDot: Float
            var maxProtoSin: Float
        }

        var clusters: [UnknownCluster] = []
        let coreAccept: Float = 0.455
        let defaultAccept: Float = 0.495
        let defaultDoubtUpper: Float = 0.555

        for face in sortedUnknown {
            let quality = face.quality ?? 0.4
            let yaw = abs(face.yaw ?? 0)
            let minPx = face.minFacePixels ?? 40

            var bestIdx = -1
            var bestDist = Float.greatestFiniteMagnitude
            for (ci, c) in clusters.enumerated() {
                guard let d = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: c.centroidF,
                    prototypes: c.prototypes,
                    referenceIDs: [],
                    minProtoDot: c.minProtoDot,
                    maxProtoSin: c.maxProtoSin,
                    maxRelevantDist: coreAccept
                ) else { continue }
                if d < bestDist { bestDist = d; bestIdx = ci }
            }

            if bestIdx >= 0 && bestDist <= coreAccept {
                clusters[bestIdx].members.append((face, bestDist))
                if quality >= 0.14 && yaw < 0.65 && minPx >= 26 && clusters[bestIdx].prototypes.count < 12 {
                    clusters[bestIdx].prototypes.append(face)
                    let p = clusters[bestIdx].prototypes
                    let w = p.map { max(0.3, $0.quality ?? 0.4) }
                    if let cf = Self.weightedCentroid(faces: p, weights: w) {
                        clusters[bestIdx].centroidF = cf
                        (clusters[bestIdx].minProtoDot, clusters[bestIdx].maxProtoSin) = Self.protoAngleBounds(centroid: cf, prototypes: p)
                    }
                }
            } else if quality >= 0.12 && minPx >= 26, let fv = face.featureVec {
                clusters.append(UnknownCluster(
                    members: [(face, 0.0)],
                    prototypes: [face],
                    centroidF: fv,
                    minProtoDot: 1.0,
                    maxProtoSin: 0.0
                ))
            }
        }

        // Stage 2b: Agglomerative cluster merging so split clusters of the same person unite cleanly.
        func clusterQualityScore(_ f: FaceRecord) -> Float {
            (f.quality ?? 0.4) - abs(f.yaw ?? 0) * 0.30 + min(1.0, (f.minFacePixels ?? 40) / 120) * 0.20
        }

        while clusters.count > 1 {
            var bestPair: (i: Int, j: Int, score: Float)?
            for i in 0..<(clusters.count - 1) {
                for j in (i + 1)..<clusters.count {
                    let cd = Self.cosineDistance(clusters[i].centroidF, clusters[j].centroidF)
                    guard cd <= 0.485 else { continue }

                    var minProto = Float.greatestFiniteMagnitude
                    var sumProto: Float = 0
                    var pairs = 0
                    for pa in clusters[i].prototypes {
                        guard let va = pa.featureVec else { continue }
                        for pb in clusters[j].prototypes {
                            guard let vb = pb.featureVec else { continue }
                            let pd = Self.cosineDistance(va, vb)
                            if pd < minProto { minProto = pd }
                            sumProto += pd
                            pairs += 1
                        }
                    }
                    let meanProto = pairs > 0 ? sumProto / Float(pairs) : cd
                    guard minProto <= 0.455, meanProto <= 0.535 else { continue }

                    let mergeScore = 0.65 * cd + 0.35 * minProto
                    if bestPair == nil || mergeScore < bestPair!.score {
                        bestPair = (i, j, mergeScore)
                    }
                }
            }

            guard let merge = bestPair else { break }
            let keep = clusters[merge.i].members.count >= clusters[merge.j].members.count ? merge.i : merge.j
            let drop = keep == merge.i ? merge.j : merge.i

            clusters[keep].members.append(contentsOf: clusters[drop].members)
            let combinedProtos = (clusters[keep].prototypes + clusters[drop].prototypes)
                .sorted { clusterQualityScore($0) > clusterQualityScore($1) }
            clusters[keep].prototypes = Array(combinedProtos.prefix(12))
            let w = clusters[keep].prototypes.map { max(0.3, $0.quality ?? 0.4) }
            if let cf = Self.weightedCentroid(faces: clusters[keep].prototypes, weights: w) {
                clusters[keep].centroidF = cf
                (clusters[keep].minProtoDot, clusters[keep].maxProtoSin) = Self.protoAngleBounds(centroid: cf, prototypes: clusters[keep].prototypes)
            }
            clusters.remove(at: drop)
        }

        // Stage 2c: Reassign all remaining unknown faces cleanly against the merged cluster centroids.
        for i in clusters.indices { clusters[i].members.removeAll() }
        var unknownDoubtsByCluster: [Int: [DoubtMatch]] = [:]

        for face in sortedUnknown {
            let quality = face.quality ?? 0.4
            let yaw = abs(face.yaw ?? 0)
            let minPx = face.minFacePixels ?? 40

            var bestIdx = -1
            var bestDist = Float.greatestFiniteMagnitude
            for (ci, c) in clusters.enumerated() {
                guard let d = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: c.centroidF,
                    prototypes: c.prototypes,
                    referenceIDs: [],
                    minProtoDot: c.minProtoDot,
                    maxProtoSin: c.maxProtoSin,
                    maxRelevantDist: defaultDoubtUpper
                ) else { continue }
                if d < bestDist { bestDist = d; bestIdx = ci }
            }

            guard bestIdx >= 0 else { continue }
            if bestDist <= defaultAccept {
                clusters[bestIdx].members.append((face, bestDist))
                if bestDist > defaultAccept - 0.03 || quality < 0.14 {
                    unknownDoubtsByCluster[bestIdx, default: []].append(DoubtMatch(
                        faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                        distance: bestDist,
                        confidence: Self.confidencePercent(distance: bestDist, threshold: defaultAccept),
                        reason: Self.doubtReason(distance: bestDist, threshold: defaultAccept,
                                                 yaw: yaw, quality: quality, minPx: minPx,
                                                 competingName: nil, inGroup: true),
                        isCurrentlyInGroup: true, competingPersonID: nil
                    ))
                }
            } else if bestDist <= defaultDoubtUpper {
                unknownDoubtsByCluster[bestIdx, default: []].append(DoubtMatch(
                    faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                    distance: bestDist,
                    confidence: Self.confidencePercent(distance: bestDist, threshold: defaultAccept),
                    reason: Self.doubtReason(distance: bestDist, threshold: defaultAccept,
                                             yaw: yaw, quality: quality, minPx: minPx,
                                             competingName: nil, inGroup: false),
                    isCurrentlyInGroup: false, competingPersonID: nil
                ))
            }
        }

        // Build final Person list.
        var result: [Person] = []
        result.reserveCapacity(knownModels.count)
        for model in knownModels {
            result.append(Self.makePerson(
                model: model,
                members: knownMembers[model.id] ?? [],
                doubts: knownDoubts[model.id] ?? [],
                name: data.names[model.id]
            ))
        }

        let hidden = hiddenSet
        var visiblePeople: [Person] = []
        var hiddenPeople: [Person] = []
        var usedIDs = Set(knownModels.map(\.id))

        for p in result {
            if hidden.contains(p.id) || hidden.contains(resolveMerge(p.id)) {
                hiddenPeople.append(p)
            } else {
                visiblePeople.append(p)
            }
        }

        for (ci, c) in clusters.enumerated() where !c.members.isEmpty {
            let matchedHiddenID = c.members.lazy.map { self.resolveMerge($0.face.id) }.first { hidden.contains($0) }
            let rawRoot = resolveMerge(c.members[0].face.id)
            let cid: String
            if let matchedHiddenID, !usedIDs.contains(matchedHiddenID) {
                cid = matchedHiddenID
            } else if usedIDs.contains(rawRoot) {
                cid = c.members.lazy.map { self.resolveMerge($0.face.id) }.first { !usedIDs.contains($0) }
                    ?? "cluster_\(c.members[0].face.id)_\(ci)"
            } else {
                cid = rawRoot
            }
            var bestPerItem: [String: (face: FaceRecord, dist: Float)] = [:]
            for m in c.members {
                if let existing = bestPerItem[m.face.itemID], existing.dist <= m.dist { continue }
                bestPerItem[m.face.itemID] = m
            }
            let itemIDs = Array(bestPerItem.keys)
            guard itemIDs.count >= 2 || data.names[cid] != nil else { continue }
            usedIDs.insert(cid)

            let rep = c.members.map(\.face).max {
                let sa = ($0.quality ?? 0.4) * Float($0.w * $0.h)
                let sb = ($1.quality ?? 0.4) * Float($1.w * $1.h)
                return sa < sb
            } ?? c.members[0].face

            let memberModels = c.members.map { entry in
                PersonFaceMember(
                    faceID: entry.face.id,
                    itemID: entry.face.itemID,
                    faceRect: entry.face.paddedRect,
                    distance: entry.dist,
                    quality: entry.face.quality ?? 0.5,
                    yaw: entry.face.yaw ?? 0,
                    isReference: false,
                    isConfirmed: false
                )
            }.sorted { $0.distance < $1.distance }

            let doubts = (unknownDoubtsByCluster[ci] ?? [])
                .filter { doubt in !itemIDs.contains(doubt.itemID) || doubt.isCurrentlyInGroup }
                .sorted { $0.distance < $1.distance }

            let person = Person(
                id: cid,
                name: data.names[cid],
                itemIDs: itemIDs,
                repItemID: rep.itemID,
                repRect: rep.paddedRect,
                members: memberModels,
                doubts: doubts,
                calibration: data.calibrations[cid] ?? PersonCalibration()
            )
            let isClusterHidden = hidden.contains(cid) || c.members.contains { hidden.contains(resolveMerge($0.face.id)) }
            if isClusterHidden {
                hiddenPeople.append(person)
            } else {
                visiblePeople.append(person)
            }
        }

        let sortPeople: (Person, Person) -> Bool = {
            let na = $0.name != nil, nb = $1.name != nil
            if na != nb { return na }
            if $0.itemIDs.count != $1.itemIDs.count { return $0.itemIDs.count > $1.itemIDs.count }
            return ($0.name ?? $0.id) < ($1.name ?? $1.id)
        }
        return (visiblePeople.sorted(by: sortPeople), hiddenPeople.sorted(by: sortPeople))
    }

    private static func doubtReason(
        distance: Float,
        threshold: Float,
        yaw: Float,
        quality: Float,
        minPx: Float,
        competingName: String?,
        inGroup: Bool
    ) -> String {
        if let competingName, !competingName.isEmpty {
            return "Close match between this person and \(competingName)"
        }
        if yaw > 0.65 {
            return "Side-angle profile"
        }
        if minPx < 34 || quality < 0.22 {
            return "Small or low-detail face"
        }
        if inGroup && distance > threshold - 0.032 {
            return "Borderline confidence — please confirm"
        }
        return "Possible match just outside threshold"
    }

    // MARK: - People Mutations & Calibration

    func rename(_ id: String, to name: String) {
        ensureLoaded()
        let key = resolveMerge(id)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            data.names.removeValue(forKey: key)
        } else {
            data.names[key] = trimmed
        }
        scheduleSave()
    }

    func merge(_ fromID: String, into toID: String) {
        ensureLoaded()
        let src = resolveMerge(fromID), dst = resolveMerge(toID)
        guard src != dst else { return }
        if data.names[dst] == nil, let n = data.names[src] { data.names[dst] = n }
        data.names.removeValue(forKey: src)

        if let srcCal = data.calibrations[src] {
            var dstCal = data.calibrations[dst] ?? PersonCalibration()
            for fid in srcCal.confirmedFaceIDs where !dstCal.confirmedFaceIDs.contains(fid) {
                dstCal.confirmedFaceIDs.append(fid)
            }
            for fid in srcCal.referenceFaceIDs where !dstCal.referenceFaceIDs.contains(fid) && dstCal.referenceFaceIDs.count < 8 {
                dstCal.referenceFaceIDs.append(fid)
            }
            for fid in srcCal.rejectedFaceIDs where !dstCal.rejectedFaceIDs.contains(fid) {
                dstCal.rejectedFaceIDs.append(fid)
            }
            dstCal.isCalibrated = dstCal.isCalibrated || srcCal.isCalibrated
            data.calibrations[dst] = dstCal
            data.calibrations.removeValue(forKey: src)
        }

        data.merges[src] = dst
        scheduleSave()
    }

    func calibrationSnapshot(for personID: String) -> PersonCalibration? {
        ensureLoaded()
        return data.calibrations[resolveMerge(personID)]
    }

    func restoreCalibration(_ snapshot: PersonCalibration?, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        data.calibrations[pid] = snapshot
        scheduleSave()
    }

    func hidePerson(_ personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var list = data.hiddenPersonIDs ?? []
        if !list.contains(pid) {
            list.append(pid)
            data.hiddenPersonIDs = list
            scheduleSave()
        }
    }

    func unhidePerson(_ personID: String, memberFaceIDs: [String] = []) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var drop = Set(memberFaceIDs.map { resolveMerge($0) })
        drop.insert(pid)
        drop.insert(personID)
        if var list = data.hiddenPersonIDs {
            list.removeAll { drop.contains($0) || drop.contains(resolveMerge($0)) }
            data.hiddenPersonIDs = list.isEmpty ? nil : list
            scheduleSave()
        }
    }

    func unhideAllPeople() {
        ensureLoaded()
        guard data.hiddenPersonIDs != nil else { return }
        data.hiddenPersonIDs = nil
        scheduleSave()
    }

    func confirmFace(_ faceID: String, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        cal.rejectedFaceIDs.removeAll { $0 == faceID }
        cal.skippedFaceIDs.removeAll { $0 == faceID }
        if !cal.confirmedFaceIDs.contains(faceID) {
            cal.confirmedFaceIDs.append(faceID)
        }
        if !cal.referenceFaceIDs.contains(faceID),
           let face = data.faces.first(where: { $0.id == faceID }),
           (face.quality ?? 0.4) >= 0.12, abs(face.yaw ?? 0) < 0.72 {
            if cal.referenceFaceIDs.count < 4 {
                cal.referenceFaceIDs.append(faceID)
            } else if cal.referenceFaceIDs.count < 6, let fv = face.featureVec {
                let refSet = Set(cal.referenceFaceIDs)
                let minDist = data.faces
                    .filter { refSet.contains($0.id) }
                    .compactMap(\.featureVec)
                    .map { Self.cosineDistance(fv, $0) }
                    .min() ?? 1.0
                if minDist >= 0.24 {
                    cal.referenceFaceIDs.append(faceID)
                }
            }
        }
        for otherID in data.calibrations.keys where otherID != pid {
            data.calibrations[otherID]?.confirmedFaceIDs.removeAll { $0 == faceID }
            data.calibrations[otherID]?.referenceFaceIDs.removeAll { $0 == faceID }
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        scheduleSave()
    }

    func rejectFace(_ faceID: String, from personID: String) {
        rejectFaces([faceID], from: personID)
    }

    func rejectFaces(_ faceIDs: [String], from personID: String) {
        guard !faceIDs.isEmpty else { return }
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        let drop = Set(faceIDs)
        cal.confirmedFaceIDs.removeAll { drop.contains($0) }
        cal.referenceFaceIDs.removeAll { drop.contains($0) }
        cal.skippedFaceIDs.removeAll { drop.contains($0) }
        for faceID in faceIDs where !cal.rejectedFaceIDs.contains(faceID) {
            cal.rejectedFaceIDs.append(faceID)
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        scheduleSave()
    }

    func skipDoubt(_ faceID: String, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        if !cal.skippedFaceIDs.contains(faceID) {
            cal.skippedFaceIDs.append(faceID)
        }
        data.calibrations[pid] = cal
        scheduleSave()
    }

    func toggleReferenceFace(_ faceID: String, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        if let idx = cal.referenceFaceIDs.firstIndex(of: faceID) {
            cal.referenceFaceIDs.remove(at: idx)
        } else {
            cal.rejectedFaceIDs.removeAll { $0 == faceID }
            if !cal.confirmedFaceIDs.contains(faceID) {
                cal.confirmedFaceIDs.append(faceID)
            }
            if cal.referenceFaceIDs.count >= 8 {
                cal.referenceFaceIDs.removeFirst()
            }
            cal.referenceFaceIDs.append(faceID)
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        scheduleSave()
    }

    func addReferenceFace(_ faceID: String, to personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        cal.rejectedFaceIDs.removeAll { $0 == faceID }
        cal.skippedFaceIDs.removeAll { $0 == faceID }
        if !cal.confirmedFaceIDs.contains(faceID) { cal.confirmedFaceIDs.append(faceID) }
        if !cal.referenceFaceIDs.contains(faceID) {
            if cal.referenceFaceIDs.count >= 8 { cal.referenceFaceIDs.removeFirst() }
            cal.referenceFaceIDs.append(faceID)
        }
        for otherID in data.calibrations.keys where otherID != pid {
            data.calibrations[otherID]?.confirmedFaceIDs.removeAll { $0 == faceID }
            data.calibrations[otherID]?.referenceFaceIDs.removeAll { $0 == faceID }
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        scheduleSave()
    }

    func createPerson(named name: String, fromFace faceID: String, removingFrom oldPersonID: String?) -> String {
        ensureLoaded()
        if let oldPersonID {
            rejectFace(faceID, from: oldPersonID)
        }
        data.names[faceID] = name
        var cal = PersonCalibration()
        cal.confirmedFaceIDs = [faceID]
        cal.referenceFaceIDs = [faceID]
        cal.isCalibrated = true
        data.calibrations[faceID] = cal
        scheduleSave()
        return faceID
    }

    func updateCalibration(
        for personID: String,
        sensitivity: Double,
        includeSideProfiles: Bool,
        markCalibrated: Bool = true
    ) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        cal.sensitivity = min(max(sensitivity, 0), 1)
        cal.includeSideProfiles = includeSideProfiles
        if markCalibrated { cal.isCalibrated = true }
        data.calibrations[pid] = cal
        scheduleSave()
    }

    func resetCalibration(for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        data.calibrations[pid] = nil
        scheduleSave()
    }

    /// Computes live match & doubt counts for the sensitivity slider without mutating saved state.
    func previewCalibration(
        personID: String,
        sensitivity: Double,
        includeSideProfiles: Bool,
        existingItemIDs: Set<String>
    ) -> (matchedCount: Int, doubtCount: Int) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var tempCal = data.calibrations[pid] ?? PersonCalibration()
        tempCal.sensitivity = sensitivity
        tempCal.includeSideProfiles = includeSideProfiles
        tempCal.isCalibrated = true
        guard let person = recalibratePerson(pid, existingItemIDs: existingItemIDs, overrideCalibration: tempCal) else {
            return (0, 0)
        }
        return (person.itemIDs.count, person.doubts.count)
    }

    func confirmFaceAndRecalibrate(
        _ faceID: String,
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        confirmFace(faceID, for: personID)
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func rejectFaceAndRecalibrate(
        _ faceID: String,
        from personID: String,
        confirmingSurvivor survivorID: String? = nil,
        existingItemIDs: Set<String>
    ) -> Person? {
        if let survivorID {
            confirmFace(survivorID, for: personID)
        }
        rejectFace(faceID, from: personID)
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func toggleReferenceFaceAndRecalibrate(
        _ faceID: String,
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        toggleReferenceFace(faceID, for: personID)
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func addReferenceFaceAndRecalibrate(
        _ faceID: String,
        to personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        addReferenceFace(faceID, to: personID)
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func updateCalibrationAndRecalibrate(
        for personID: String,
        sensitivity: Double,
        includeSideProfiles: Bool,
        markCalibrated: Bool = true,
        existingItemIDs: Set<String>
    ) -> Person? {
        updateCalibration(
            for: personID,
            sensitivity: sensitivity,
            includeSideProfiles: includeSideProfiles,
            markCalibrated: markCalibrated
        )
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func restoreCalibrationAndRecalibrate(
        _ snapshot: PersonCalibration?,
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        restoreCalibration(snapshot, for: personID)
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func allDetectedFaces(existingItemIDs: Set<String>, currentPeople: [Person]) -> [DetectedFaceSummary] {
        ensureLoaded()
        var ownerByFaceID: [String: String] = [:]
        for p in currentPeople {
            for m in p.members { ownerByFaceID[m.faceID] = p.id }
        }
        return data.faces
            .filter { existingItemIDs.contains($0.itemID) && ($0.featureVec?.count ?? 0) == 128 }
            .sorted { ($0.quality ?? 0) > ($1.quality ?? 0) }
            .map { face in
                DetectedFaceSummary(
                    faceID: face.id,
                    itemID: face.itemID,
                    faceRect: face.paddedRect,
                    quality: face.quality ?? 0.4,
                    assignedPersonID: ownerByFaceID[face.id]
                )
            }
    }

    func facesInItem(_ itemID: String, currentPeople: [Person]) -> [ItemFacePreview] {
        ensureLoaded()
        var assignedByFaceID: [String: (person: Person, member: PersonFaceMember)] = [:]
        var doubtByFaceID: [String: (person: Person, doubt: DoubtMatch)] = [:]
        for p in currentPeople {
            for m in p.members {
                assignedByFaceID[m.faceID] = (p, m)
            }
            for d in p.doubts {
                if let existing = doubtByFaceID[d.faceID], existing.doubt.confidence >= d.confidence { continue }
                doubtByFaceID[d.faceID] = (p, d)
            }
        }
        return data.faces
            .filter { $0.itemID == itemID && $0.w > 0 && $0.h > 0 }
            .map { face in
                let assigned = assignedByFaceID[face.id]
                let doubt = assigned == nil ? doubtByFaceID[face.id] : nil
                return ItemFacePreview(
                    faceID: face.id,
                    itemID: face.itemID,
                    faceRect: face.paddedRect,
                    quality: face.quality ?? 0.4,
                    personID: assigned?.person.id,
                    personName: assigned?.person.name ?? doubt?.person.name,
                    isConfirmed: assigned?.member.isConfirmed ?? false,
                    isReference: assigned?.member.isReference ?? false,
                    doubtPersonID: doubt?.person.id,
                    doubtConfidence: doubt?.doubt.confidence
                )
            }
            .sorted { a, b in
                let rankA = a.personID != nil ? 0 : (a.doubtPersonID != nil ? 1 : 2)
                let rankB = b.personID != nil ? 0 : (b.doubtPersonID != nil ? 1 : 2)
                if rankA != rankB { return rankA < rankB }
                return a.faceRect.minX < b.faceRect.minX
            }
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
