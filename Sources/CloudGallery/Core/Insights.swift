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
    /// Video frame timestamp in seconds (nil for photos or single-thumbnail scans).
    var frameTime: Double? = nil

    var paddedRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    var tightRect: CGRect {
        if let tx, let ty, let tw, let th { return CGRect(x: tx, y: ty, width: tw, height: th) }
        return paddedRect
    }
}

struct PersonDataLimits: Hashable, Codable, Sendable {
    var maxReferenceAnchors: Int = 8
    var maxPrototypes: Int = 24
    var maxConfirmedAnchors: Int = 96
    var maxSubModes: Int = 8
    var diversityScore: Double = 0.5
    var reason: String = "Balanced capacity"

    static let `default` = PersonDataLimits()
}

struct FaceDataOptimizationSummary: Sendable, Equatable {
    let beforeFaces: Int
    let afterFaces: Int
    let removedStaleFaces: Int
    let deduplicatedFaces: Int
    let compactedLegacyFields: Int
    let prunedCalibrationRefs: Int
    let anchorsRefinedPeople: Int
    let beforeBytes: Int64
    let afterBytes: Int64

    var totalItemsCleaned: Int {
        removedStaleFaces + deduplicatedFaces + compactedLegacyFields + prunedCalibrationRefs
    }

    var savedBytes: Int64 {
        max(0, beforeBytes - afterBytes)
    }
}

struct PersonCalibration: Codable, Hashable, Sendable {
    /// 0.0 (Strict) ... 0.5 (Balanced) ... 1.0 (Broad). Default 0.45.
    var sensitivity: Double = 0.45
    /// Allow side-profile / lower-quality faces to match automatically when close.
    var includeSideProfiles: Bool = true
    /// User-selected best reference anchor face IDs (capacity scales dynamically per person).
    var referenceFaceIDs: [String] = []
    /// Faces explicitly confirmed by the user as belonging to this person.
    var confirmedFaceIDs: [String] = []
    /// Faces explicitly rejected by the user ("Not this person").
    var rejectedFaceIDs: [String] = []
    /// Doubt faces the user chose "Skip for now" on.
    var skippedFaceIDs: [String] = []
    /// True once the user saves calibration or confirms/rejects faces via calibration.
    var isCalibrated: Bool = false
    /// When true, automatic background refresh will not modify `referenceFaceIDs`.
    var lockReferenceAnchors: Bool? = nil
    /// When true (default), dynamically tightens or widens match threshold per person based on face data & lookalikes.
    var dynamicThreshold: Bool? = nil

    var anchorsLocked: Bool { lockReferenceAnchors ?? false }
    var isDynamicThresholdEnabled: Bool { dynamicThreshold ?? true }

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
    var frameTime: Double? = nil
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
    var frameTime: Double? = nil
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
    var frameTime: Double? = nil
    let quality: Float
    let assignedPersonID: String?
}

struct ItemFacePreview: Identifiable, Hashable, Sendable {
    var id: String { faceID }
    let faceID: String
    let itemID: String
    let faceRect: CGRect
    var frameTime: Double? = nil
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
    var repFrameTime: Double? = nil
    var members: [PersonFaceMember] = []
    var doubts: [DoubtMatch] = []
    var calibration: PersonCalibration = PersonCalibration()
    var effectiveAcceptThreshold: Float? = nil
    var thresholdAdjustment: Float = 0
    var dataLimits: PersonDataLimits = .default
    var modelSummary: String? = nil

    var doubtCount: Int { doubts.count }
}

struct ScannedMediaFrame: Sendable {
    let image: CGImage
    let frameTime: Double?
}

enum FaceScanLoadResult: Sendable {
    case loaded(frames: [ScannedMediaFrame], scanTag: String)
    case unavailable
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
            vDSP_vadd(v1, 1, v2, 1, &sum, 1, vDSP_Length(v1.count))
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
        let shape = arr.shape
        let strides = arr.strides
        let isContiguousFloat32 = arr.dataType == .float32
            && strides.last?.intValue == 1
            && (shape.count == 1 || shape.dropLast().allSatisfy { $0.intValue == 1 })
        if isContiguousFloat32 {
            let src = arr.dataPointer.assumingMemoryBound(to: Float.self)
            vec.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress?.update(from: src, count: count)
            }
        } else {
            for i in 0..<count {
                vec[i] = arr[i].floatValue
            }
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
        var frameTime: Double? = nil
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

    private struct KnownBaseModel {
        let id: String
        let refSet: Set<String>
        let confirmedSet: Set<String>
        let rejectedSet: Set<String>
        let harvestedIDs: Set<String>
        let anchors: [FaceRecord]
        let confirmedAnchors: [FaceRecord]
        let rejectedFaces: [FaceRecord]
        let centroidF: [Float]
        let subCentroids: [[Float]]
        let minProtoDot: Float
        let maxProtoSin: Float
        let posP88: Float?
        let singleConfirmDist: Float?
        let minNegDist: Float
        let robustNegDist: Float
        let minCompetitorDist: Float
        let posSpread: Float
        let confAnchorCount: Int
        let dataLimits: PersonDataLimits
        let hasMetricWeights: Bool
        let signature: String
        let otherSeedHash: Int
    }

    private struct KnownModelsCache {
        let existingItemIDs: Set<String>
        let rawFaceCount: Int
        let scannedCount: Int
        let metricWeights: [Float]?
        let baseModelsByID: [String: KnownBaseModel]
    }

    private struct PreviewCandidate {
        let face: FaceRecord
        let faceID: String
        let itemID: String
        let frameKey: String
        let distance: Float
        let nearestProtoDist: Float
        let minRejDist: Float
        let yaw: Float
        let quality: Float
        let minPx: Float
        let skipped: Bool
        let betterCount: Int
        let hasCloseCompetitor: Bool
        let competingMargin: Float
        let competingDist: Float
    }

    private struct CalibrationPreviewCache {
        let personID: String
        let existingItemIDs: Set<String>
        let rawFaceCount: Int
        let scannedCount: Int
        let stateSignature: String
        let baseModel: KnownBaseModel
        let confirmedItemIDs: Set<String>
        let claimedFrames: Set<String>
        let candidates: [PreviewCandidate]
    }

    private var data = Saved()
    private var loaded = false
    private var pendingSaveTask: Task<Void, Never>?
    private var faceSpaceCache: FaceSpaceCache?
    private var knownModelsCache: KnownModelsCache?
    private var calibrationPreviewCache: CalibrationPreviewCache?
    private var modelVersionCounter: Int = 0

    private func invalidateFaceCaches(keepModels: Bool = false) {
        faceSpaceCache = nil
        if !keepModels {
            knownModelsCache = nil
        }
        calibrationPreviewCache = nil
        modelVersionCounter &+= 1
    }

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
            FaceAnchor(itemID: f.itemID, x: f.x, y: f.y, w: f.w, h: f.h, frameTime: f.frameTime)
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
        invalidateFaceCaches()
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Clears face detections so every photo is re-scanned with the latest model while preserving saved names and calibration feedback.
    func prepareRescanPreservingNames() {
        ensureLoaded()
        preservePeopleForRescan()
        invalidateFaceCaches()
        save()
    }

    func faceDataSizeBytes() -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Compacts stored face embeddings, prunes stale/duplicate records, normalizes merge & calibration tables,
    /// and refines unlocked reference anchors to each person's dynamic capacity without discarding user decisions.
    func optimizeFaceData(
        existingItemIDs: Set<String>,
        progress: (@Sendable (Double, String) async -> Void)? = nil
    ) async -> FaceDataOptimizationSummary {
        ensureLoaded()
        let beforeBytes = faceDataSizeBytes()
        let beforeFaces = data.faces.count

        var removedStaleFaces = 0
        var deduplicatedFaces = 0
        var compactedLegacyFields = 0
        var prunedCalibrationRefs = 0
        var anchorsRefinedPeople = 0

        await progress?(0.06, "Resolving merged people & calibrations…")
        await Task.yield()

        // 1. Flatten merge chains and consolidate names, calibrations, and hidden IDs onto resolved root IDs.
        var normalizedMerges: [String: String] = [:]
        for src in data.merges.keys {
            let dst = resolveMerge(src)
            if dst != src { normalizedMerges[src] = dst }
        }

        var mergedNames: [String: String] = [:]
        for (pid, name) in data.names where resolveMerge(pid) == pid {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { mergedNames[pid] = trimmed }
        }
        for (pid, name) in data.names.sorted(by: { $0.key < $1.key }) {
            let dst = resolveMerge(pid)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, mergedNames[dst] == nil {
                mergedNames[dst] = trimmed
            }
        }

        var mergedCals: [String: PersonCalibration] = [:]
        for (pid, cal) in data.calibrations where resolveMerge(pid) == pid {
            mergedCals[pid] = cal
        }
        for (pid, srcCal) in data.calibrations.sorted(by: { $0.key < $1.key }) {
            let dst = resolveMerge(pid)
            guard dst != pid else { continue }
            var dstCal = mergedCals[dst] ?? PersonCalibration()
            for fid in srcCal.confirmedFaceIDs where !dstCal.confirmedFaceIDs.contains(fid) {
                dstCal.confirmedFaceIDs.append(fid)
            }
            for fid in srcCal.referenceFaceIDs where !dstCal.referenceFaceIDs.contains(fid) {
                dstCal.referenceFaceIDs.append(fid)
            }
            for fid in srcCal.rejectedFaceIDs where !dstCal.rejectedFaceIDs.contains(fid) {
                dstCal.rejectedFaceIDs.append(fid)
            }
            for fid in srcCal.skippedFaceIDs where !dstCal.skippedFaceIDs.contains(fid) {
                dstCal.skippedFaceIDs.append(fid)
            }
            dstCal.isCalibrated = dstCal.isCalibrated || srcCal.isCalibrated
            mergedCals[dst] = dstCal
        }

        var normalizedHidden: [String] = []
        var hiddenSeen = Set<String>()
        for pid in data.hiddenPersonIDs ?? [] {
            let resolved = resolveMerge(pid)
            if hiddenSeen.insert(resolved).inserted {
                normalizedHidden.append(resolved)
            }
        }

        data.merges = normalizedMerges
        data.names = mergedNames
        data.calibrations = mergedCals
        data.hiddenPersonIDs = normalizedHidden.isEmpty ? nil : normalizedHidden

        var protectedFaceIDs = Set<String>()
        protectedFaceIDs.formUnion(data.names.keys)
        protectedFaceIDs.formUnion(data.calibrations.keys)
        protectedFaceIDs.formUnion(data.hiddenPersonIDs ?? [])
        for cal in data.calibrations.values {
            protectedFaceIDs.formUnion(cal.referenceFaceIDs)
            protectedFaceIDs.formUnion(cal.confirmedFaceIDs)
            protectedFaceIDs.formUnion(cal.rejectedFaceIDs)
        }

        // 2. Deduplicate faces by ID, prune removed items & broken vectors, and strip unused legacy blobs.
        await progress?(0.18, "Cleaning stored face embeddings…")
        await Task.yield()
        var byID: [String: FaceRecord] = [:]
        byID.reserveCapacity(data.faces.count)
        var orderedUniqueIDs: [String] = []
        orderedUniqueIDs.reserveCapacity(data.faces.count)

        for face in data.faces {
            if let existing = byID[face.id] {
                deduplicatedFaces += 1
                let existingValid = (existing.featureVec?.count ?? 0) == 128
                let newValid = (face.featureVec?.count ?? 0) == 128
                if (!existingValid && newValid) || (existingValid == newValid && (face.quality ?? 0) > (existing.quality ?? 0)) {
                    byID[face.id] = face
                }
            } else {
                byID[face.id] = face
                orderedUniqueIDs.append(face.id)
            }
        }

        var cleanedFaces: [FaceRecord] = []
        cleanedFaces.reserveCapacity(orderedUniqueIDs.count)
        var brokenItemIDs = Set<String>()
        var validItemIDsWithFaces = Set<String>()
        let filterByLibrary = !existingItemIDs.isEmpty

        for fid in orderedUniqueIDs {
            guard var face = byID[fid] else { continue }
            if filterByLibrary && !existingItemIDs.contains(face.itemID) {
                removedStaleFaces += 1
                continue
            }
            guard (face.featureVec?.count ?? 0) == 128 else {
                removedStaleFaces += 1
                brokenItemIDs.insert(face.itemID)
                continue
            }
            if face.print != nil || face.landmarkVec != nil {
                face.print = nil
                face.landmarkVec = nil
                compactedLegacyFields += 1
            }
            validItemIDsWithFaces.insert(face.itemID)
            cleanedFaces.append(face)
        }

        for itemID in brokenItemIDs where !validItemIDsWithFaces.contains(itemID) {
            data.scanned.removeValue(forKey: itemID)
        }

        if filterByLibrary {
            for scannedID in Array(data.scanned.keys) where !existingItemIDs.contains(scannedID) {
                data.scanned.removeValue(forKey: scannedID)
            }
            for idx in data.legacySeeds.indices.reversed() {
                var seed = data.legacySeeds[idx]
                if let aid = seed.anchorItemID, !existingItemIDs.contains(aid) {
                    seed.anchorItemID = nil
                }
                if var conf = seed.confirmedAnchors {
                    conf.removeAll { !existingItemIDs.contains($0.itemID) }
                    seed.confirmedAnchors = conf.isEmpty ? nil : conf
                }
                if var refs = seed.referenceAnchors {
                    refs.removeAll { !existingItemIDs.contains($0.itemID) }
                    seed.referenceAnchors = refs.isEmpty ? nil : refs
                }
                if var rej = seed.rejectedAnchors {
                    rej.removeAll { !existingItemIDs.contains($0.itemID) }
                    seed.rejectedAnchors = rej.isEmpty ? nil : rej
                }
                if seed.anchorItemID == nil && seed.confirmedAnchors == nil && seed.referenceAnchors == nil && seed.rejectedAnchors == nil {
                    data.legacySeeds.remove(at: idx)
                } else {
                    data.legacySeeds[idx] = seed
                }
            }
        }

        // Deduplicate near-identical video-frame detections on the same item without disturbing protected IDs.
        await progress?(0.34, "Checking duplicate & video face detections…")
        await Task.yield()
        var indicesByItem: [String: [Int]] = [:]
        for (idx, face) in cleanedFaces.enumerated() {
            indicesByItem[face.itemID, default: []].append(idx)
        }
        var dropFaceIndices = Set<Int>()
        for (_, indices) in indicesByItem where indices.count > 1 {
            let hasVideoFrames = indices.contains { cleanedFaces[$0].frameTime != nil }
            guard hasVideoFrames else { continue }
            let sorted = indices.sorted { a, b in
                let pa = protectedFaceIDs.contains(cleanedFaces[a].id)
                let pb = protectedFaceIDs.contains(cleanedFaces[b].id)
                if pa != pb { return pa }
                let qa = cleanedFaces[a].quality ?? 0.4
                let qb = cleanedFaces[b].quality ?? 0.4
                if qa != qb { return qa > qb }
                return cleanedFaces[a].id < cleanedFaces[b].id
            }
            var kept: [FaceRecord] = []
            for idx in sorted {
                let cand = cleanedFaces[idx]
                if protectedFaceIDs.contains(cand.id) {
                    kept.append(cand)
                    continue
                }
                guard let cv = cand.featureVec else {
                    kept.append(cand)
                    continue
                }
                let isDup = kept.contains { k in
                    guard let kv = k.featureVec else { return false }
                    let timeClose: Bool = {
                        switch (cand.frameTime, k.frameTime) {
                        case (.some(let t1), .some(let t2)): return abs(t1 - t2) <= 0.35
                        case (.none, .none): return true
                        default: return false
                        }
                    }()
                    guard timeClose || Self.rectScore(cand.paddedRect, k.paddedRect) > -0.35 else { return false }
                    return Self.cosineDistance(cv, kv) <= 0.14
                }
                if isDup {
                    dropFaceIndices.insert(idx)
                    deduplicatedFaces += 1
                } else {
                    kept.append(cand)
                }
            }
        }
        if !dropFaceIndices.isEmpty {
            cleanedFaces = cleanedFaces.enumerated().compactMap { dropFaceIndices.contains($0.offset) ? nil : $0.element }
        }
        data.faces = cleanedFaces

        // 3. Prune stale, duplicate, or conflicting IDs in calibrations, names, merges, and hidden people.
        await progress?(0.48, "Pruning stale calibration links…")
        await Task.yield()
        let validFaceIDs = Set(data.faces.map(\.id))

        func dedupeValid(_ ids: [String], excluding: Set<String>) -> [String] {
            var out: [String] = []
            var seen = Set<String>()
            for id in ids {
                if !validFaceIDs.contains(id) || excluding.contains(id) || !seen.insert(id).inserted {
                    prunedCalibrationRefs += 1
                    continue
                }
                out.append(id)
            }
            return out
        }

        for pid in Array(data.calibrations.keys) {
            guard var cal = data.calibrations[pid] else { continue }
            cal.rejectedFaceIDs = dedupeValid(cal.rejectedFaceIDs, excluding: [])
            let rejSet = Set(cal.rejectedFaceIDs)
            cal.confirmedFaceIDs = dedupeValid(cal.confirmedFaceIDs, excluding: rejSet)
            cal.referenceFaceIDs = dedupeValid(cal.referenceFaceIDs, excluding: rejSet)
            for ref in cal.referenceFaceIDs where !cal.confirmedFaceIDs.contains(ref) {
                cal.confirmedFaceIDs.append(ref)
            }
            let decided = rejSet.union(cal.confirmedFaceIDs)
            cal.skippedFaceIDs = dedupeValid(cal.skippedFaceIDs, excluding: decided)

            if !validFaceIDs.contains(pid)
                && cal.confirmedFaceIDs.isEmpty
                && cal.referenceFaceIDs.isEmpty
                && cal.rejectedFaceIDs.isEmpty
                && data.names[pid] == nil {
                data.calibrations.removeValue(forKey: pid)
                prunedCalibrationRefs += 1
            } else {
                data.calibrations[pid] = cal
            }
        }

        for pid in Array(data.names.keys) {
            let cal = data.calibrations[pid]
            let hasFaces = validFaceIDs.contains(pid)
                || !(cal?.confirmedFaceIDs.isEmpty ?? true)
                || !(cal?.referenceFaceIDs.isEmpty ?? true)
            if !hasFaces {
                data.names.removeValue(forKey: pid)
                prunedCalibrationRefs += 1
            }
        }

        if var hidden = data.hiddenPersonIDs {
            hidden.removeAll { pid in
                !validFaceIDs.contains(pid) && data.names[pid] == nil && data.calibrations[pid] == nil
            }
            data.hiddenPersonIDs = hidden.isEmpty ? nil : hidden
        }

        for (src, dst) in data.merges {
            if !validFaceIDs.contains(dst) && data.names[dst] == nil && data.calibrations[dst] == nil {
                data.merges.removeValue(forKey: src)
            }
        }

        // 4. Rebuild models & refine unlocked reference anchors up to each person's dynamic capacity.
        let activeItemIDs = existingItemIDs.isEmpty ? Set(data.faces.map(\.itemID)) : existingItemIDs
        invalidateFaceCaches()
        if !activeItemIDs.isEmpty && !data.faces.isEmpty {
            await progress?(0.64, "Rebuilding adaptive face models…")
            await Task.yield()
            let partitioned = peoplePartitioned(existingItemIDs: activeItemIDs)
            let allPeople = partitioned.visible + partitioned.hidden
            let facesByID = Dictionary(data.faces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

            let totalPeople = max(1, allPeople.count)
            let reportStep = max(1, totalPeople / 12)
            for (personIdx, person) in allPeople.enumerated() {
                if personIdx % reportStep == 0 || personIdx + 1 == allPeople.count {
                    let frac = 0.68 + 0.22 * (Double(personIdx + 1) / Double(totalPeople))
                    await progress?(frac, "Refining reference anchors (\(personIdx + 1)/\(totalPeople))…")
                    await Task.yield()
                }
                guard data.names[person.id] != nil || data.calibrations[person.id] != nil,
                      !person.calibration.anchorsLocked,
                      person.members.count >= 2 else { continue }

                var cal = data.calibrations[person.id] ?? person.calibration
                let rejected = Set(cal.rejectedFaceIDs)
                let cleanPool = person.members.compactMap { member -> FaceRecord? in
                    guard !rejected.contains(member.faceID),
                          let f = facesByID[member.faceID],
                          f.featureVec != nil else { return nil }
                    let q = f.quality ?? 0.4
                    let yaw = abs(f.yaw ?? 0)
                    let minPx = f.minFacePixels ?? 40
                    guard q >= 0.16 && yaw < 0.85 && minPx >= 28 else { return nil }
                    return member.isConfirmed || member.distance <= 0.44 ? f : nil
                }
                let fallbackPool = person.members.compactMap { member -> FaceRecord? in
                    guard !rejected.contains(member.faceID),
                          let f = facesByID[member.faceID],
                          f.featureVec != nil else { return nil }
                    return f
                }
                let pool = cleanPool.count >= 4 ? cleanPool : fallbackPool
                guard pool.count >= 2 else { continue }

                let limit = person.dataLimits.maxReferenceAnchors
                let poolIDs = Set(pool.map(\.id))

                // Keep existing crisp non-redundant manual reference stars, dropping blurry or near-duplicate ones.
                let sortedExistingRefs = cal.referenceFaceIDs
                    .compactMap { facesByID[$0] }
                    .filter { poolIDs.contains($0.id) && ($0.quality ?? 0.4) >= 0.16 }
                    .sorted { ($0.quality ?? 0) > ($1.quality ?? 0) }
                var keptGoodRefs: [FaceRecord] = []
                for ref in sortedExistingRefs {
                    guard keptGoodRefs.count < limit, let rv = ref.featureVec else { continue }
                    let redundant = keptGoodRefs.contains { existing in
                        guard let ev = existing.featureVec else { return false }
                        return Self.cosineDistance(rv, ev) < 0.16
                    }
                    if !redundant {
                        keptGoodRefs.append(ref)
                    }
                }
                let keptGoodIDs = Set(keptGoodRefs.map(\.id))
                let targetRefCount = min(limit, pool.count)

                let needsRefinement = keptGoodRefs.count < cal.referenceFaceIDs.count
                    || cal.referenceFaceIDs.count != targetRefCount
                guard needsRefinement else { continue }

                let picked = Self.selectDiversePrototypes(
                    from: pool,
                    refSet: keptGoodIDs,
                    confirmedSet: Set(cal.confirmedFaceIDs),
                    limit: limit
                )
                let newRefIDs = picked.map(\.id)
                if !newRefIDs.isEmpty && newRefIDs != cal.referenceFaceIDs {
                    cal.referenceFaceIDs = newRefIDs
                    for fid in newRefIDs where !cal.confirmedFaceIDs.contains(fid) {
                        cal.confirmedFaceIDs.append(fid)
                    }
                    cal.isCalibrated = true
                    data.calibrations[person.id] = cal
                    anchorsRefinedPeople += 1
                }
            }

            if anchorsRefinedPeople > 0 {
                await progress?(0.92, "Updating dynamic thresholds & people…")
                await Task.yield()
                invalidateFaceCaches()
                _ = peoplePartitioned(existingItemIDs: activeItemIDs)
            }
        }

        await progress?(0.96, "Saving optimised face database…")
        await Task.yield()
        save()
        let afterBytes = faceDataSizeBytes()
        await progress?(1.0, "Optimisation complete")
        return FaceDataOptimizationSummary(
            beforeFaces: beforeFaces,
            afterFaces: data.faces.count,
            removedStaleFaces: removedStaleFaces,
            deduplicatedFaces: deduplicatedFaces,
            compactedLegacyFields: compactedLegacyFields,
            prunedCalibrationRefs: prunedCalibrationRefs,
            anchorsRefinedPeople: anchorsRefinedPeople,
            beforeBytes: beforeBytes,
            afterBytes: afterBytes
        )
    }

    func scanCounts(
        items: [MediaItem],
        acceptedScanTags: @Sendable (MediaItem) -> Set<String>
    ) -> (done: Int, total: Int) {
        ensureLoaded()
        var done = 0
        for item in items {
            if let existing = data.scanned[item.id], acceptedScanTags(item).contains(existing) {
                done += 1
            }
        }
        return (done, items.count)
    }

    // MARK: - Face Scanning (5-Landmark Aligned SFace Core ML)

    func scanFaces(
        items: [MediaItem],
        batchSize: Int = 4,
        interItemDelayNs: UInt64 = 0,
        pauseWhile: (@Sendable () async -> Bool)? = nil,
        onFacesKept: (@Sendable (MediaItem, [FaceRecord], [ScannedMediaFrame]) async -> Void)? = nil,
        acceptedScanTags: @Sendable (MediaItem) -> Set<String>,
        frames: @escaping @Sendable (MediaItem) async -> FaceScanLoadResult,
        progress: @Sendable (Int, Int) async -> Void
    ) async {
        ensureLoaded()
        let todo = items.filter { item in
            guard item.kind == .photo || item.kind == .video else { return false }
            guard let existing = data.scanned[item.id] else { return true }
            return !acceptedScanTags(item).contains(existing)
        }
        guard !todo.isEmpty else { return }

        let total = todo.count
        let effectiveBatch = max(1, batchSize)
        var done = 0
        var idx = 0

        await progress(0, total)

        while idx < total {
            if Task.isCancelled { break }
            if let pauseWhile {
                while await pauseWhile() {
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                if Task.isCancelled { break }
            }

            let end = min(idx + effectiveBatch, total)
            let chunk = Array(todo[idx..<end])
            idx = end

            let results = await withTaskGroup(of: (String, String, [FaceRecord]?)?.self) { group -> [(String, String, [FaceRecord]?)] in
                for item in chunk {
                    group.addTask {
                        if Task.isCancelled { return nil }
                        switch await frames(item) {
                        case .unavailable:
                            return (item.id, "", nil)
                        case .loaded(let loadedFrames, let scanTag):
                            guard !loadedFrames.isEmpty else {
                                return (item.id, "", nil)
                            }
                            var allFaces: [FaceRecord] = []
                            for frame in loadedFrames {
                                if Task.isCancelled { return nil }
                                let found = Self.detect(in: frame.image, itemID: item.id, frameTime: frame.frameTime)
                                allFaces.append(contentsOf: found)
                            }
                            let finalFaces = item.kind == .video ? Self.deduplicateVideoFaces(allFaces) : allFaces
                            if !finalFaces.isEmpty, let onFacesKept {
                                await onFacesKept(item, finalFaces, loadedFrames)
                            }
                            return (item.id, scanTag, finalFaces)
                        }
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
                    invalidateFaceCaches()
                }
                done += 1
            }

            let progressStep = effectiveBatch == 1 ? 1 : 20
            let saveStep = effectiveBatch == 1 ? 5 : 40
            if done % progressStep < effectiveBatch || done == total {
                await progress(done, total)
            }
            if done % saveStep < effectiveBatch || done == total {
                save()
            }

            if interItemDelayNs > 0 && idx < total && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interItemDelayNs)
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

    nonisolated private static func detect(in cg: CGImage, itemID: String, frameTime: Double? = nil) -> [FaceRecord] {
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
                minFacePixels: minPx,
                frameTime: frameTime
            ))
        }
        return detected
    }

    /// Merges repeated detections of the same person across different sampled frames of a video,
    /// keeping the sharpest / best-posed detection and its timestamp. Faces detected in the same frame
    /// are never collapsed together.
    nonisolated private static func deduplicateVideoFaces(_ faces: [FaceRecord]) -> [FaceRecord] {
        guard faces.count > 1 else { return faces }

        func visualScore(_ f: FaceRecord) -> Float {
            let q = f.quality ?? 0.3
            let pose = max(0.35, 1.0 - abs(f.yaw ?? 0) * 0.45)
            let size = min(1.4, max(0.5, (f.minFacePixels ?? 40) / 80))
            return q * pose * size
        }

        func sameFrame(_ a: Double?, _ b: Double?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case let (ta?, tb?): return abs(ta - tb) < 0.05
            default: return false
            }
        }

        let sorted = faces.sorted { visualScore($0) > visualScore($1) }
        var kept: [FaceRecord] = []
        kept.reserveCapacity(min(sorted.count, 24))

        for candidate in sorted {
            guard let cv = candidate.featureVec else { continue }
            var duplicate = false
            for existing in kept {
                if sameFrame(existing.frameTime, candidate.frameTime) { continue }
                guard let ev = existing.featureVec else { continue }
                if cosineDistance(ev, cv) < 0.38 {
                    duplicate = true
                    break
                }
            }
            if !duplicate {
                kept.append(candidate)
                if kept.count >= 24 { break }
            }
        }
        return kept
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

    private static func protoAngleBounds(
        centroid: [Float],
        prototypes: [FaceRecord],
        confirmedAnchors: [FaceRecord] = [],
        subCentroids: [[Float]] = []
    ) -> (minDot: Float, maxSin: Float) {
        var minDot: Float = 1.0
        for p in prototypes {
            guard let pv = p.featureVec else { continue }
            let d = cosineDot(centroid, pv)
            if d < minDot { minDot = d }
        }
        for c in confirmedAnchors {
            guard let cv = c.featureVec else { continue }
            let d = cosineDot(centroid, cv)
            if d < minDot { minDot = d }
        }
        for sc in subCentroids {
            let d = cosineDot(centroid, sc)
            if d < minDot { minDot = d }
        }
        return (minDot, sqrt(max(0, 1.0 - minDot * minDot)))
    }

    private static func buildSubCentroids(
        from anchorFaces: [FaceRecord],
        refSet: Set<String>,
        confirmedSet: Set<String>,
        maxModes: Int = 8
    ) -> [[Float]] {
        let valid = anchorFaces.filter { ($0.featureVec?.count ?? 0) == 128 }
        guard !valid.isEmpty else { return [] }

        let ordered = valid.sorted { a, b in
            let ra = refSet.contains(a.id) ? 2 : (confirmedSet.contains(a.id) ? 1 : 0)
            let rb = refSet.contains(b.id) ? 2 : (confirmedSet.contains(b.id) ? 1 : 0)
            if ra != rb { return ra > rb }
            let qa = (a.quality ?? 0.4) - abs(a.yaw ?? 0) * 0.25
            let qb = (b.quality ?? 0.4) - abs(b.yaw ?? 0) * 0.25
            if qa != qb { return qa > qb }
            return a.id < b.id
        }

        var modeSeeds: [[Float]] = []
        var modeBuckets: [[FaceRecord]] = []
        let modeRadius: Float = 0.32

        for f in ordered {
            guard let fv = f.featureVec else { continue }
            var bestIdx = -1
            var bestDist = Float.greatestFiniteMagnitude
            for (mi, seed) in modeSeeds.enumerated() {
                let d = cosineDistance(fv, seed)
                if d < bestDist {
                    bestDist = d
                    bestIdx = mi
                }
            }
            if bestIdx >= 0 && bestDist <= modeRadius {
                modeBuckets[bestIdx].append(f)
            } else if modeSeeds.count < maxModes {
                modeSeeds.append(fv)
                modeBuckets.append([f])
            } else if bestIdx >= 0 {
                modeBuckets[bestIdx].append(f)
            }
        }

        var out: [[Float]] = []
        out.reserveCapacity(modeBuckets.count)
        for bucket in modeBuckets {
            let bw = burstWeights(for: bucket, sqrtDampening: true)
            let w: [Float] = bucket.enumerated().map { idx, f in
                let role: Float = refSet.contains(f.id) ? 2.0 : (confirmedSet.contains(f.id) ? 1.4 : 0.9)
                return role * bw[idx]
            }
            if let c = weightedCentroid(faces: bucket, weights: w) {
                out.append(c)
            }
        }
        return out
    }

    private static func fastPrototypeDistance(
        face: FaceRecord,
        centroidFeature: [Float],
        subCentroids: [[Float]] = [],
        prototypes: [FaceRecord],
        confirmedAnchors: [FaceRecord] = [],
        referenceIDs: Set<String>,
        confirmedIDs: Set<String> = [],
        minProtoDot: Float,
        maxProtoSin: Float,
        maxRelevantDist: Float
    ) -> Float? {
        guard let fv = face.featureVec else { return nil }
        let centDot = cosineDot(fv, centroidFeature)
        let centD = max(0, min(2.0, 1.0 - centDot))
        if centDot < minProtoDot {
            let maxNeighborDot = minProtoDot * centDot + maxProtoSin * sqrt(max(0, 1.0 - centDot * centDot))
            let minProtoCosDist = max(0, min(2.0, 1.0 - maxNeighborDot))
            let minEffectiveCent = subCentroids.isEmpty ? centD : min(centD, 0.30 * centD + 0.70 * minProtoCosDist)
            let lbBlended = 0.40 * minEffectiveCent + 0.60 * minProtoCosDist
            let hasShortcut = !referenceIDs.isEmpty || !confirmedIDs.isEmpty
            let shortcutMargin: Float = referenceIDs.isEmpty ? 0.024 : 0.014
            let lb = hasShortcut ? min(lbBlended, minProtoCosDist + shortcutMargin) : lbBlended
            if lb - 1e-4 > maxRelevantDist {
                return nil
            }
        }
        return prototypeDistanceWithCentD(
            face: face,
            fv: fv,
            centD: centD,
            subCentroids: subCentroids,
            prototypes: prototypes,
            confirmedAnchors: confirmedAnchors,
            referenceIDs: referenceIDs,
            confirmedIDs: confirmedIDs
        )
    }

    private static func prototypeDistanceWithCentD(
        face: FaceRecord,
        fv: [Float],
        centD: Float,
        subCentroids: [[Float]] = [],
        prototypes: [FaceRecord],
        confirmedAnchors: [FaceRecord] = [],
        referenceIDs: Set<String>,
        confirmedIDs: Set<String> = []
    ) -> Float {
        var bestProto = Float.greatestFiniteMagnitude
        var secondProto = Float.greatestFiniteMagnitude
        var bestProtoYaw: Float = 0
        var bestRef = Float.greatestFiniteMagnitude
        var bestRefYaw: Float = 0
        var bestConf = Float.greatestFiniteMagnitude
        var bestConfYaw: Float = 0

        for p in prototypes {
            guard let pv = p.featureVec else { continue }
            let d = cosineDistance(fv, pv)
            let pyaw = abs(p.yaw ?? 0)
            if d < bestProto {
                secondProto = bestProto
                bestProto = d
                bestProtoYaw = pyaw
            } else if d < secondProto {
                secondProto = d
            }
            if referenceIDs.contains(p.id), d < bestRef {
                bestRef = d
                bestRefYaw = pyaw
            }
            if confirmedIDs.contains(p.id), d < bestConf {
                bestConf = d
                bestConfYaw = pyaw
            }
        }

        for c in confirmedAnchors {
            let isRef = referenceIDs.contains(c.id)
            let isConf = confirmedIDs.contains(c.id)
            guard (isRef || isConf), let cv = c.featureVec else { continue }
            let d = cosineDistance(fv, cv)
            let cyaw = abs(c.yaw ?? 0)
            if isRef, d < bestRef {
                bestRef = d
                bestRefYaw = cyaw
            }
            if isConf, d < bestConf {
                bestConf = d
                bestConfYaw = cyaw
            }
        }

        var effectiveCentD = centD
        if !subCentroids.isEmpty {
            var bestSub = Float.greatestFiniteMagnitude
            for sc in subCentroids {
                let d = cosineDistance(fv, sc)
                if d < bestSub { bestSub = d }
            }
            if bestSub < Float.greatestFiniteMagnitude {
                effectiveCentD = min(centD, 0.30 * centD + 0.70 * bestSub)
            }
        }

        let nearest = bestProto < Float.greatestFiniteMagnitude ? bestProto : effectiveCentD
        let top2 = secondProto < Float.greatestFiniteMagnitude ? (nearest + secondProto) * 0.5 : nearest
        let faceYaw = abs(face.yaw ?? 0)
        // Only apply a slight caution penalty on extreme side angles matched strictly against frontal anchors.
        let yawPenalty: Float = (faceYaw > 0.85 && bestProtoYaw < 0.45) ? 0.015 : 0
        var result = 0.40 * effectiveCentD + 0.38 * nearest + 0.22 * top2 + yawPenalty
        if bestRef < Float.greatestFiniteMagnitude {
            let refYawPenalty: Float = (faceYaw > 0.85 && bestRefYaw < 0.45) ? 0.015 : 0
            result = min(result, bestRef + 0.014 + refYawPenalty)
        }
        if bestConf < Float.greatestFiniteMagnitude {
            let confYawPenalty: Float = (faceYaw > 0.85 && bestConfYaw < 0.45) ? 0.015 : 0
            result = min(result, bestConf + 0.024 + confYawPenalty)
        }
        return result
    }

    private static func weightedCentroid(faces: [FaceRecord], weights: [Float]) -> [Float]? {
        guard let dim = faces.first?.featureVec?.count, dim > 0 else { return nil }
        var sum = [Float](repeating: 0, count: dim)
        var used = 0
        let n = vDSP_Length(dim)
        sum.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            for (i, f) in faces.enumerated() {
                guard let v = f.featureVec, v.count == dim else { continue }
                var w = i < weights.count ? weights[i] : 1.0
                v.withUnsafeBufferPointer { src in
                    guard let srcBase = src.baseAddress else { return }
                    vDSP_vsma(srcBase, 1, &w, dstBase, 1, dstBase, 1, n)
                }
                used += 1
            }
        }
        guard used > 0 else { return nil }
        return l2Normalize(sum)
    }

    private static func faceDistance(_ a: FaceRecord, _ b: FaceRecord) -> Float {
        guard let fa = a.featureVec, let fb = b.featureVec else { return 2.0 }
        let d = cosineDistance(fa, fb)
        let ya = abs(a.yaw ?? 0), yb = abs(b.yaw ?? 0)
        let extremeMismatch = (ya > 0.85 && yb < 0.45) || (yb > 0.85 && ya < 0.45)
        return d + (extremeMismatch ? 0.015 : 0)
    }

    private static func prototypeDistance(
        face: FaceRecord,
        centroidFeature: [Float],
        subCentroids: [[Float]] = [],
        prototypes: [FaceRecord],
        confirmedAnchors: [FaceRecord] = [],
        referenceIDs: Set<String>,
        confirmedIDs: Set<String> = []
    ) -> Float {
        guard let fv = face.featureVec else { return 2.0 }
        let centD = cosineDistance(fv, centroidFeature)
        return prototypeDistanceWithCentD(
            face: face,
            fv: fv,
            centD: centD,
            subCentroids: subCentroids,
            prototypes: prototypes,
            confirmedAnchors: confirmedAnchors,
            referenceIDs: referenceIDs,
            confirmedIDs: confirmedIDs
        )
    }

    private static func nearestPrototypeDistance(
        to face: FaceRecord,
        in prototypes: [FaceRecord],
        confirmedAnchors: [FaceRecord] = []
    ) -> Float {
        guard let fv = face.featureVec else { return Float.greatestFiniteMagnitude }
        var best = Float.greatestFiniteMagnitude
        for p in prototypes {
            guard let pv = p.featureVec else { continue }
            let d = cosineDistance(fv, pv)
            if d < best { best = d }
        }
        for c in confirmedAnchors {
            guard let cv = c.featureVec else { continue }
            let d = cosineDistance(fv, cv)
            if d < best { best = d }
        }
        return best
    }

    private static func minRejectedDistance(to face: FaceRecord, rejectedFaces: [FaceRecord]) -> Float {
        guard !rejectedFaces.isEmpty else { return Float.greatestFiniteMagnitude }
        var best = Float.greatestFiniteMagnitude
        for r in rejectedFaces {
            let rd = faceDistance(face, r)
            if rd < best { best = rd }
        }
        return best
    }

    private static func isBorderlineMatch(
        distance: Float,
        acceptT: Float,
        nearestProtoDist: Float,
        competingID: String?,
        competingMargin: Float = 0,
        competingDist: Float = Float.greatestFiniteMagnitude,
        minRejDist: Float,
        quality: Float,
        minPx: Float
    ) -> Bool {
        if competingID != nil {
            let closeRace = competingMargin < 0.018
            let weakAnchorRace = distance > acceptT - 0.055
                && nearestProtoDist > 0.30
                && competingDist <= acceptT + 0.025
                && competingMargin < 0.032
            if closeRace || weakAnchorRace {
                return true
            }
        }
        if minRejDist < min(acceptT + 0.018, distance + 0.048)
            && (nearestProtoDist > minRejDist - 0.045 || distance > acceptT - 0.040) {
            return true
        }
        if (quality < 0.12 || minPx < 26) && distance > acceptT - 0.050 && nearestProtoDist > 0.28 {
            return true
        }
        return distance > acceptT - 0.010 && nearestProtoDist > min(acceptT - 0.048, 0.40)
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

    private static func frameKey(for face: FaceRecord) -> String {
        if let ft = face.frameTime {
            return "\(face.itemID)#t\(Int((ft * 10).rounded()))"
        }
        return face.itemID
    }

    private static func burstWeights(for faces: [FaceRecord], sqrtDampening: Bool = false) -> [Float] {
        let count = faces.count
        guard count >= 3 else { return [Float](repeating: 1.0, count: count) }
        var weights = [Float](repeating: 1.0, count: count)
        for i in 0..<count {
            guard let vi = faces[i].featureVec else { continue }
            var neighbors = 1
            for j in 0..<count where j != i {
                if faces[j].itemID == faces[i].itemID {
                    neighbors += 1
                } else if let vj = faces[j].featureVec, cosineDistance(vi, vj) < 0.08 {
                    neighbors += 1
                }
            }
            if neighbors > 1 {
                weights[i] = sqrtDampening ? (1.0 / sqrt(Float(neighbors))) : (1.0 / Float(neighbors))
            }
        }
        return weights
    }

    private static func weightedQuantile(_ entries: [(value: Float, weight: Float)], q: Float) -> Float {
        guard !entries.isEmpty else { return 0 }
        let sorted = entries.sorted { $0.value < $1.value }
        let totalW = sorted.reduce(Float(0)) { $0 + max(0.001, $1.weight) }
        guard totalW > 0 else { return sorted[sorted.count - 1].value }
        let target = totalW * min(max(q, 0), 1)
        var acc: Float = 0
        for entry in sorted {
            acc += max(0.001, entry.weight)
            if acc >= target { return entry.value }
        }
        return sorted[sorted.count - 1].value
    }

    /// Computes shrinkage Fisher diagonal weights across all calibrated/named people and rejections,
    /// amplifying identity-stable dimensions and suppressing dimensions shared with rejected lookalikes.
    private static func computeCalibratedWeights(
        rawFacesByID: [String: FaceRecord],
        knownSpecs: [(id: String, confirmedIDs: Set<String>, rejectedIDs: Set<String>)]
    ) -> [Float]? {
        let dim = 128
        let vLen = vDSP_Length(dim)
        var withinVar = [Float](repeating: 0, count: dim)
        var withinSampleCount = 0
        var withinWeightSum: Float = 0
        var centroids: [(id: String, cent: [Float])] = []
        var personConfirmedVecs: [(id: String, vecs: [[Float]])] = []
        var betweenVar = [Float](repeating: 0, count: dim)
        var betweenWeightSum: Float = 0
        var betweenEventCount = 0
        var diffScratch = [Float](repeating: 0, count: dim)

        func addWeightedSum(_ v: [Float], weight: Float, into sum: inout [Float]) {
            var w = weight
            v.withUnsafeBufferPointer { src in
                sum.withUnsafeMutableBufferPointer { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    vDSP_vsma(s, 1, &w, d, 1, d, 1, vLen)
                }
            }
        }

        func addWeightedSqDiff(_ a: [Float], _ b: [Float], weight: Float, into acc: inout [Float]) {
            var w = weight
            diffScratch.withUnsafeMutableBufferPointer { scratch in
                guard let sb = scratch.baseAddress else { return }
                vDSP_vsub(b, 1, a, 1, sb, 1, vLen)
                vDSP_vsq(sb, 1, sb, 1, vLen)
                acc.withUnsafeMutableBufferPointer { dst in
                    guard let db = dst.baseAddress else { return }
                    vDSP_vsma(sb, 1, &w, db, 1, db, 1, vLen)
                }
            }
        }

        for spec in knownSpecs {
            let posFaces = spec.confirmedIDs.compactMap { rawFacesByID[$0] }.filter { ($0.featureVec?.count ?? 0) == dim }
            guard !posFaces.isEmpty else { continue }
            let bw = burstWeights(for: posFaces, sqrtDampening: false)
            var sum = [Float](repeating: 0, count: dim)
            var vecs: [[Float]] = []
            vecs.reserveCapacity(posFaces.count)
            for (idx, f) in posFaces.enumerated() {
                guard let v = f.featureVec else { continue }
                vecs.append(v)
                addWeightedSum(v, weight: bw[idx], into: &sum)
            }
            guard let cent = l2Normalize(sum) else { continue }
            centroids.append((spec.id, cent))
            personConfirmedVecs.append((spec.id, vecs))

            if posFaces.count >= 2 {
                for (idx, f) in posFaces.enumerated() {
                    guard let v = f.featureVec else { continue }
                    let w = bw[idx]
                    addWeightedSqDiff(v, cent, weight: w, into: &withinVar)
                    withinWeightSum += w
                    withinSampleCount += 1
                }
            }

            // Hard rejected impostors teach the metric which dimensions confuse this person with others.
            for rid in spec.rejectedIDs {
                guard let rv = rawFacesByID[rid]?.featureVec, rv.count == dim else { continue }
                let d = cosineDistance(rv, cent)
                if d < 0.66 {
                    let w: Float = d < 0.52 ? 1.6 : 1.0
                    addWeightedSqDiff(rv, cent, weight: w, into: &betweenVar)
                    betweenWeightSum += w
                    betweenEventCount += 1
                }
            }
        }

        // Cross-person distinct centroid pairs and hard cross-person neighbors sharpen separation between similar people.
        if centroids.count >= 2 {
            for i in 0..<(centroids.count - 1) {
                for j in (i + 1)..<centroids.count {
                    let d = cosineDistance(centroids[i].cent, centroids[j].cent)
                    if d < 0.78 {
                        let w: Float = d < 0.58 ? 1.6 : 1.0
                        addWeightedSqDiff(centroids[i].cent, centroids[j].cent, weight: w, into: &betweenVar)
                        betweenWeightSum += w
                        betweenEventCount += 1
                    }
                }
            }

            // Close cross-person confirmed faces act as natural hard negatives.
            for (id, cent) in centroids {
                for (otherID, otherVecs) in personConfirmedVecs where otherID != id {
                    var bestOtherVec: [Float]?
                    var bestDist: Float = 0.54
                    for ov in otherVecs {
                        let d = cosineDistance(ov, cent)
                        if d < bestDist {
                            bestDist = d
                            bestOtherVec = ov
                        }
                    }
                    if let hardNeg = bestOtherVec {
                        let w: Float = 1.15
                        addWeightedSqDiff(hardNeg, cent, weight: w, into: &betweenVar)
                        betweenWeightSum += w
                        betweenEventCount += 1
                    }
                }
            }
        }

        guard withinSampleCount >= 2, withinWeightSum > 0.4, betweenEventCount >= 1, betweenWeightSum > 0 else { return nil }
        let alpha = Float(betweenEventCount) / Float(betweenEventCount + 20)
        guard alpha > 0.03 else { return nil }

        let wDen = withinWeightSum
        let bDen = betweenWeightSum
        let reg: Float = 0.0025
        var weights = [Float](repeating: 1.0, count: dim)
        var sumSq: Float = 0
        for k in 0..<dim {
            let vw = withinVar[k] / wDen
            let vb = betweenVar[k] / bDen
            let rawW = sqrt((vb + reg) / (vw + reg))
            let shrunk = (1.0 - alpha) * 1.0 + alpha * rawW
            let clamped = min(1.44, max(0.74, shrunk))
            weights[k] = clamped
            sumSq += clamped * clamped
        }
        let rms = sqrt(sumSq / Float(dim))
        guard rms > 1e-6 else { return nil }
        for k in 0..<dim { weights[k] /= rms }
        return weights
    }

    /// Selects up to `limit` diverse prototypes: all reference stars first, then greedy farthest-point sampling
    /// across confirmed faces so side angles, expressions, glasses, and ages are always represented without redundant burst clones.
    private static func selectDiversePrototypes(
        from anchorFaces: [FaceRecord],
        refSet: Set<String>,
        confirmedSet: Set<String>,
        limit: Int = 24
    ) -> [FaceRecord] {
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
            var bestMinDist: Float = 0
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
                let qualFactor = 0.72 + 0.28 * min(1.0, q / 0.35)
                let confBoost: Float = confirmedSet.contains(cand.id) ? 1.25 : 1.0
                let score = minDist * qualFactor * confBoost
                if score > bestScore {
                    bestScore = score
                    bestMinDist = minDist
                    bestCandidate = cand
                }
            }
            guard let chosen = bestCandidate else { break }
            // Skip near-identical burst frames once we already have at least 3 distinct prototypes.
            if picked.count >= 3 && bestMinDist < 0.055 { break }
            picked.append(chosen)
            pickedIDs.insert(chosen.id)
        }
        return picked
    }

    /// Retains all reference anchors plus up to `limit` diverse confirmed faces (prioritizing the user's
    /// most recent confirmations so newly verified poses, events, or duplicate copies immediately validate matching photos).
    private static func buildConfirmedAnchors(
        from seedAnchors: [FaceRecord],
        confirmedIDsInOrder: [String],
        refSet: Set<String>,
        confirmedSet: Set<String>,
        limit: Int = 96
    ) -> [FaceRecord] {
        var byID: [String: FaceRecord] = [:]
        byID.reserveCapacity(seedAnchors.count)
        for f in seedAnchors where f.featureVec != nil {
            byID[f.id] = f
        }

        var kept: [FaceRecord] = seedAnchors
            .filter { refSet.contains($0.id) && $0.featureVec != nil }
            .sorted { ($0.quality ?? 0) > ($1.quality ?? 0) }
        var keptIDs = Set(kept.map(\.id))

        func tryAppend(_ candidate: FaceRecord) {
            guard kept.count < limit,
                  !keptIDs.contains(candidate.id),
                  let cv = candidate.featureVec else { return }
            if kept.count >= 12 {
                for k in kept {
                    guard let kv = k.featureVec else { continue }
                    if cosineDistance(cv, kv) < 0.055 { return }
                }
            }
            kept.append(candidate)
            keptIDs.insert(candidate.id)
        }

        // Preserve newest user confirmations first so recent verification clicks always remain represented.
        for cid in confirmedIDsInOrder.reversed() {
            if kept.count >= limit { break }
            if let f = byID[cid], confirmedSet.contains(cid) {
                tryAppend(f)
            }
        }

        // Fill with any remaining confirmed/root seeds (e.g. from merged clusters or highest quality).
        let remaining = seedAnchors
            .filter { confirmedSet.contains($0.id) && !keptIDs.contains($0.id) && $0.featureVec != nil }
            .sorted { ($0.quality ?? 0) > ($1.quality ?? 0) }
        for f in remaining {
            if kept.count >= limit { break }
            tryAppend(f)
        }
        return kept
    }

    private struct TrainedCentroid {
        let centroid: [Float]
        let posSum: [Float]
        let negDelta: [Float]
        let faceWeights: [String: Float]
    }

    /// Learns a discriminative centroid via burst-aware hard-positive weighting + Rocchio negative-margin push away
    /// from rejected lookalikes and close competing people, retaining sufficient statistics for Leave-One-Out boundary evaluation.
    private static func trainDiscriminativeCentroid(
        anchorFaces: [FaceRecord],
        refSet: Set<String>,
        confirmedSet: Set<String>,
        rejectedFaces: [FaceRecord],
        competingCentroids: [[Float]] = []
    ) -> TrainedCentroid? {
        let bWeights = burstWeights(for: anchorFaces, sqrtDampening: true)
        let baseWeights: [Float] = anchorFaces.enumerated().map { idx, f in
            let roleWeight: Float = refSet.contains(f.id) ? 2.2 : (confirmedSet.contains(f.id) ? 1.4 : 0.9)
            return roleWeight * bWeights[idx]
        }
        guard let initialCent = weightedCentroid(faces: anchorFaces, weights: baseWeights) else { return nil }

        let dim = initialCent.count
        let vLen = vDSP_Length(dim)
        var posSum = [Float](repeating: 0, count: dim)
        var faceWeights: [String: Float] = [:]
        faceWeights.reserveCapacity(anchorFaces.count)
        var used = 0

        posSum.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            for (idx, f) in anchorFaces.enumerated() {
                guard let fv = f.featureVec, fv.count == dim else { continue }
                var w = baseWeights[idx]
                if confirmedSet.contains(f.id) {
                    let d = cosineDistance(fv, initialCent)
                    if d > 0.22 {
                        w += min(1.05, (d - 0.22) * 3.0) * bWeights[idx]
                    }
                }
                faceWeights[f.id] = w
                fv.withUnsafeBufferPointer { src in
                    guard let srcBase = src.baseAddress else { return }
                    vDSP_vsma(srcBase, 1, &w, dstBase, 1, dstBase, 1, vLen)
                }
                used += 1
            }
        }
        guard used > 0, let mu0 = l2Normalize(posSum) else { return nil }

        var sumNormSq: Float = 0
        vDSP_svesq(posSum, 1, &sumNormSq, vLen)
        let posSumNorm = sqrt(sumNormSq)

        var mu = mu0
        let confirmedVecs = anchorFaces.filter { confirmedSet.contains($0.id) }.compactMap(\.featureVec)
        let posVecs = confirmedVecs.isEmpty ? anchorFaces.compactMap(\.featureVec) : confirmedVecs
        if (!rejectedFaces.isEmpty || !competingCentroids.isEmpty) && !posVecs.isEmpty {
            func meanPosSim(_ c: [Float]) -> Float {
                var total: Float = 0
                for v in posVecs { total += 1.0 - cosineDistance(v, c) }
                return total / Float(posVecs.count)
            }

            let baselineSim = meanPosSim(mu)
            for _ in 0..<5 {
                var next = mu
                var pushed = false
                next.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for r in rejectedFaces {
                        guard let rv = r.featureVec, rv.count == dim else { continue }
                        let d = cosineDistance(rv, mu)
                        if d < 0.59 {
                            var step = -0.20 * (0.59 - d)
                            rv.withUnsafeBufferPointer { src in
                                guard let srcBase = src.baseAddress else { return }
                                vDSP_vsma(srcBase, 1, &step, dstBase, 1, dstBase, 1, vLen)
                            }
                            pushed = true
                        }
                    }
                    for cv in competingCentroids where cv.count == dim {
                        let d = cosineDistance(cv, mu)
                        if d < 0.54 {
                            var step = -0.08 * (0.54 - d)
                            cv.withUnsafeBufferPointer { src in
                                guard let srcBase = src.baseAddress else { return }
                                vDSP_vsma(srcBase, 1, &step, dstBase, 1, dstBase, 1, vLen)
                            }
                            pushed = true
                        }
                    }
                }
                guard pushed, let normalized = l2Normalize(next) else { break }
                if meanPosSim(normalized) >= baselineSim - 0.008 {
                    mu = normalized
                } else {
                    break
                }
            }
        }

        var negDelta = [Float](repeating: 0, count: dim)
        if posSumNorm > 1e-6 {
            var scale = posSumNorm
            vDSP_vsub(mu0, 1, mu, 1, &negDelta, 1, vLen)
            negDelta.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                vDSP_vsmul(base, 1, &scale, base, 1, vLen)
            }
        }
        return TrainedCentroid(centroid: mu, posSum: posSum, negDelta: negDelta, faceWeights: faceWeights)
    }

    private struct KnownSpec {
        let id: String
        var cal: PersonCalibration
        var refSet: Set<String>
        var confirmedSet: Set<String>
        var rejectedSet: Set<String>
    }

    private struct FaceSpace {
        let existingItemIDs: Set<String>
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
        var confirmedAnchors: [FaceRecord]
        var positiveAnchors: [FaceRecord]
        var rejectedFaces: [FaceRecord]
        var centroidF: [Float]
        var subCentroids: [[Float]]
        var minProtoDot: Float
        var maxProtoSin: Float
        var effectiveAccept: Float
        var effectiveDoubtUpper: Float
        var thresholdAdjustment: Float
        var dataLimits: PersonDataLimits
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
            existingItemIDs: existingItemIDs,
            rawFaces: rawFaces,
            rawFacesByID: rawFacesByID,
            faces: faces,
            facesByID: facesByID,
            knownSpecs: knownSpecs,
            metricWeights: metricWeights
        )
    }

    private static func specSignature(for spec: KnownSpec, hasRootFallback: Bool) -> String {
        let refs = spec.refSet.sorted().joined(separator: ",")
        let confs = spec.confirmedSet.sorted().joined(separator: ",")
        let rejs = spec.rejectedSet.sorted().joined(separator: ",")
        return "\(spec.id)|\(hasRootFallback ? 1 : 0)|r:\(refs)|c:\(confs)|x:\(rejs)"
    }

    private static func fnv1aHash(_ strings: [String]) -> Int {
        var h: UInt64 = 14695981039346656037
        for s in strings {
            for b in s.utf8 {
                h ^= UInt64(b)
                h &*= 1099511628211
            }
            h ^= 0xff
            h &*= 1099511628211
        }
        return Int(truncatingIfNeeded: h)
    }

    /// Two-hop semi-supervised support harvesting around user-confirmed / seed anchors.
    /// When the user confirms even a single photo (e.g. a side angle, lighting change, or event),
    /// this safely discovers its consistent local cluster neighborhood so one confirmation validates
    /// the whole group while strictly honoring rejection and competing-person safety margins.
    private static func harvestSafeSupportAnchors(
        for spec: KnownSpec,
        seedAnchors: [FaceRecord],
        rejectedFaces: [FaceRecord],
        otherSeedVecs: [[Float]],
        allSeedIDs: Set<String>,
        in space: FaceSpace
    ) -> [FaceRecord] {
        let seedVecs = seedAnchors.compactMap(\.featureVec)
        guard !seedVecs.isEmpty else { return [] }
        let rejectedVecs = rejectedFaces.compactMap(\.featureVec)

        var claimedFrames = Set(seedAnchors.map { frameKey(for: $0) })
        var pickedIDs = Set(seedAnchors.map(\.id))

        func minDist(_ v: [Float], to vecs: [[Float]]) -> Float {
            var best = Float.greatestFiniteMagnitude
            for u in vecs {
                let d = cosineDistance(v, u)
                if d < best { best = d }
            }
            return best
        }

        // Hop 1: high-confidence direct matches around ANY seed anchor (multi-modal, not diluted by global centroid).
        let smallSeedSet = seedAnchors.count <= 6
        var hop1Candidates: [(face: FaceRecord, dist: Float)] = []
        for f in space.faces {
            guard !allSeedIDs.contains(f.id),
                  !pickedIDs.contains(f.id),
                  !spec.rejectedSet.contains(f.id),
                  !claimedFrames.contains(frameKey(for: f)),
                  (f.quality ?? 0.4) >= 0.13,
                  (f.minFacePixels ?? 40) >= 26,
                  let fv = f.featureVec else { continue }

            let bestSeedD = minDist(fv, to: seedVecs)
            let q = f.quality ?? 0.4
            let yaw = abs(f.yaw ?? 0)
            let hop1Max: Float = (smallSeedSet && q >= 0.18 && yaw < 0.78) ? 0.440 : 0.428
            guard bestSeedD <= hop1Max else { continue }
            guard yaw < 0.85 || bestSeedD <= 0.380 else { continue }

            let minRej = minDist(fv, to: rejectedVecs)
            if minRej < Float.greatestFiniteMagnitude {
                let reqMargin: Float = minRej < 0.56 ? 0.10 : 0.085
                guard bestSeedD + reqMargin < minRej else { continue }
            }
            let minOther = minDist(fv, to: otherSeedVecs)
            if minOther < Float.greatestFiniteMagnitude {
                let compMargin: Float = smallSeedSet ? 0.072 : 0.060
                guard bestSeedD + compMargin < minOther else { continue }
            }
            hop1Candidates.append((f, bestSeedD))
        }

        hop1Candidates.sort { $0.dist < $1.dist }
        let round1Cap = max(24, min(84, 32 + seedAnchors.count * 2 + rejectedFaces.count * 2))
        var round1: [FaceRecord] = []
        round1.reserveCapacity(round1Cap)
        for cand in hop1Candidates {
            let fkey = frameKey(for: cand.face)
            if claimedFrames.contains(fkey) { continue }
            if round1.count >= 12, let fv = cand.face.featureVec {
                let minToRound1 = minDist(fv, to: round1.compactMap(\.featureVec))
                if minToRound1 < 0.075 { continue }
            }
            round1.append(cand.face)
            pickedIDs.insert(cand.face.id)
            claimedFrames.insert(fkey)
            if round1.count >= round1Cap { break }
        }

        // Hop 2: triangle-corroborated bridge expansion through verified Hop-1 anchors.
        let pool1Vecs = seedVecs + round1.compactMap(\.featureVec)
        var hop2Candidates: [(face: FaceRecord, dist: Float)] = []
        if !round1.isEmpty {
            for f in space.faces {
                guard !allSeedIDs.contains(f.id),
                      !pickedIDs.contains(f.id),
                      !spec.rejectedSet.contains(f.id),
                      !claimedFrames.contains(frameKey(for: f)),
                      (f.quality ?? 0.4) >= 0.14,
                      (f.minFacePixels ?? 40) >= 26,
                      let fv = f.featureVec else { continue }

                var best1 = Float.greatestFiniteMagnitude
                var second1 = Float.greatestFiniteMagnitude
                for pv in pool1Vecs {
                    let d = cosineDistance(fv, pv)
                    if d < best1 {
                        second1 = best1
                        best1 = d
                    } else if d < second1 {
                        second1 = d
                    }
                }
                guard best1 <= 0.385 else { continue }
                let corroborated = second1 <= 0.475 || (best1 <= 0.335 && abs(f.yaw ?? 0) < 0.65)
                guard corroborated else { continue }

                let minRej = minDist(fv, to: rejectedVecs)
                if minRej < Float.greatestFiniteMagnitude {
                    guard best1 + 0.095 < minRej else { continue }
                }
                let minOther = minDist(fv, to: otherSeedVecs)
                if minOther < Float.greatestFiniteMagnitude {
                    guard best1 + 0.075 < minOther else { continue }
                }
                hop2Candidates.append((f, best1))
            }
        }

        hop2Candidates.sort { $0.dist < $1.dist }
        let round2Cap = max(16, min(48, 22 + seedAnchors.count + rejectedFaces.count))
        var round2: [FaceRecord] = []
        round2.reserveCapacity(round2Cap)
        for cand in hop2Candidates {
            let fkey = frameKey(for: cand.face)
            if claimedFrames.contains(fkey) { continue }
            if round2.count >= 10, let fv = cand.face.featureVec {
                let minToRound2 = minDist(fv, to: round2.compactMap(\.featureVec))
                if minToRound2 < 0.075 { continue }
            }
            round2.append(cand.face)
            pickedIDs.insert(cand.face.id)
            claimedFrames.insert(fkey)
            if round2.count >= round2Cap { break }
        }

        return round1 + round2
    }

    /// Computes dynamic per-person capacity limits (`maxReferenceAnchors`, `maxPrototypes`,
    /// `maxConfirmedAnchors`, `maxSubModes`) so small consistent clusters stay lean while
    /// high-volume, multi-angle, video-heavy, or lookalike-contested people automatically expand.
    private static func computeDataLimits(
        anchorFaces: [FaceRecord],
        centroid: [Float],
        confirmedCount: Int,
        rejectedCount: Int,
        competingCentroids: [[Float]] = []
    ) -> PersonDataLimits {
        let sampleCount = max(anchorFaces.count, confirmedCount)
        var distances: [Float] = []
        distances.reserveCapacity(anchorFaces.count)
        var yawBuckets = Set<Int>()
        var hasVideoFrames = false

        for f in anchorFaces {
            if f.frameTime != nil { hasVideoFrames = true }
            if let yaw = f.yaw {
                let mag = abs(yaw)
                let sign = yaw >= 0 ? 1 : -1
                if mag < 0.25 {
                    yawBuckets.insert(0)
                } else if mag < 0.60 {
                    yawBuckets.insert(sign)
                } else {
                    yawBuckets.insert(sign * 2)
                }
            }
            if let fv = f.featureVec, fv.count == centroid.count {
                distances.append(cosineDistance(fv, centroid))
            }
        }
        distances.sort()
        let p85Spread: Float = distances.isEmpty ? 0.16 : distances[min(distances.count - 1, Int(Float(distances.count - 1) * 0.85))]
        let closeCompetitors = competingCentroids.filter {
            $0.count == centroid.count && cosineDistance($0, centroid) < 0.56
        }.count

        var demand: Float = 0
        if sampleCount <= 8 {
            demand -= 0.35
        } else if sampleCount <= 22 {
            demand -= 0.14
        } else if sampleCount >= 320 {
            demand += 0.58
        } else if sampleCount >= 160 {
            demand += 0.40
        } else if sampleCount >= 75 {
            demand += 0.22
        }

        if p85Spread < 0.155 && sampleCount < 25 {
            demand -= 0.15
        } else if p85Spread >= 0.30 {
            demand += 0.30
        } else if p85Spread >= 0.23 {
            demand += 0.18
        }

        if yawBuckets.count >= 3 { demand += 0.12 }
        if hasVideoFrames { demand += 0.08 }

        let boundaryPressure = min(0.32, Float(rejectedCount) * 0.03 + Float(closeCompetitors) * 0.08)
        demand += boundaryPressure

        let maxRef: Int
        if demand <= -0.30 {
            maxRef = 4
        } else if demand <= -0.10 {
            maxRef = 6
        } else if demand < 0.18 {
            maxRef = 8
        } else if demand < 0.42 {
            maxRef = 10
        } else if demand < 0.68 {
            maxRef = 12
        } else if demand < 0.90 {
            maxRef = 14
        } else {
            maxRef = 16
        }

        let maxProtos = max(10, min(56, Int((28.0 + demand * 24.0).rounded())))
        let maxConfirmed = max(32, min(256, Int((112.0 + demand * 110.0).rounded())))
        let maxModes = max(3, min(16, Int((8.0 + demand * 6.0).rounded())))
        let diversityScore = min(1.0, max(0.0, Double((demand + 0.50) / 1.50)))

        let reason: String
        if maxRef > 8 {
            if boundaryPressure >= 0.12 && p85Spread >= 0.23 {
                reason = "Expanded for pose diversity & lookalikes"
            } else if boundaryPressure >= 0.12 {
                reason = "Expanded for lookalike disambiguation"
            } else if sampleCount >= 160 {
                reason = "Expanded for large multi-pose library"
            } else {
                reason = "Expanded for pose & lighting spread"
            }
        } else if maxRef < 8 {
            reason = "Compact for small consistent set"
        } else {
            reason = "Balanced capacity"
        }

        return PersonDataLimits(
            maxReferenceAnchors: maxRef,
            maxPrototypes: maxProtos,
            maxConfirmedAnchors: maxConfirmed,
            maxSubModes: maxModes,
            diversityScore: diversityScore,
            reason: reason
        )
    }

    private static func buildBaseModel(
        for spec: KnownSpec,
        seedAnchors: [FaceRecord],
        otherSeedVecs: [[Float]],
        otherCentroids: [[Float]],
        allSeedIDs: Set<String>,
        otherSeedHash: Int,
        in space: FaceSpace
    ) -> KnownBaseModel? {
        let pid = spec.id
        let refSet = spec.refSet
        let rejectedSet = spec.rejectedSet
        let confirmedSet = spec.confirmedSet
        let facesByID = space.facesByID

        guard !seedAnchors.isEmpty else { return nil }
        let rejectedFaces = spec.cal.rejectedFaceIDs.compactMap { facesByID[$0] }

        let harvested = harvestSafeSupportAnchors(
            for: spec,
            seedAnchors: seedAnchors,
            rejectedFaces: rejectedFaces,
            otherSeedVecs: otherSeedVecs,
            allSeedIDs: allSeedIDs,
            in: space
        )
        let harvestedIDs = Set(harvested.map(\.id))
        let anchorFaces = seedAnchors + harvested

        guard let trained = Self.trainDiscriminativeCentroid(
            anchorFaces: anchorFaces,
            refSet: refSet,
            confirmedSet: confirmedSet,
            rejectedFaces: rejectedFaces,
            competingCentroids: otherCentroids
        ) else { return nil }

        let centF = trained.centroid
        let dataLimits = Self.computeDataLimits(
            anchorFaces: anchorFaces,
            centroid: centF,
            confirmedCount: confirmedSet.count,
            rejectedCount: rejectedFaces.count,
            competingCentroids: otherCentroids
        )
        let prototypes = Self.selectDiversePrototypes(
            from: anchorFaces,
            refSet: refSet,
            confirmedSet: confirmedSet,
            limit: dataLimits.maxPrototypes
        )
        let confirmedAnchors = Self.buildConfirmedAnchors(
            from: seedAnchors,
            confirmedIDsInOrder: spec.cal.confirmedFaceIDs,
            refSet: refSet,
            confirmedSet: confirmedSet,
            limit: dataLimits.maxConfirmedAnchors
        )
        let subCentroids = Self.buildSubCentroids(
            from: anchorFaces,
            refSet: refSet,
            confirmedSet: confirmedSet,
            maxModes: dataLimits.maxSubModes
        )
        let (minProtoDot, maxProtoSin) = Self.protoAngleBounds(
            centroid: centF,
            prototypes: prototypes,
            confirmedAnchors: confirmedAnchors,
            subCentroids: subCentroids
        )

        var minCompetitorDist = Float.greatestFiniteMagnitude
        for oc in otherCentroids where oc.count == centF.count {
            let d = cosineDistance(centF, oc)
            if d < minCompetitorDist { minCompetitorDist = d }
        }

        var spreadSum: Float = 0
        var spreadCount = 0
        let spreadSource = anchorFaces.filter { confirmedSet.contains($0.id) }
        for f in (spreadSource.isEmpty ? anchorFaces : spreadSource) {
            guard let fv = f.featureVec, fv.count == centF.count else { continue }
            spreadSum += cosineDistance(fv, centF)
            spreadCount += 1
        }
        let posSpread: Float = spreadCount > 0 ? (spreadSum / Float(spreadCount)) : 0.16

        var negDists: [Float] = []
        if !rejectedFaces.isEmpty {
            negDists.reserveCapacity(rejectedFaces.count)
            for r in rejectedFaces {
                let rd = Self.prototypeDistance(
                    face: r,
                    centroidFeature: centF,
                    subCentroids: subCentroids,
                    prototypes: prototypes,
                    confirmedAnchors: confirmedAnchors,
                    referenceIDs: [],
                    confirmedIDs: []
                )
                negDists.append(rd)
            }
            negDists.sort()
        }
        let minNegDist = negDists.first ?? Float.greatestFiniteMagnitude
        let robustNegDist: Float
        if negDists.count >= 4 {
            robustNegDist = negDists[min(negDists.count - 1, negDists.count / 5)]
        } else if negDists.count >= 2 {
            robustNegDist = 0.35 * negDists[0] + 0.65 * negDists[1]
        } else {
            robustNegDist = minNegDist
        }

        var posP88: Float? = nil
        var singleConfirmDist: Float? = nil
        let confAnchorFaces = anchorFaces.filter { confirmedSet.contains($0.id) }
        if confAnchorFaces.count >= 2 {
            let confBurstWeights = Self.burstWeights(for: confAnchorFaces, sqrtDampening: false)
            var posEntries: [(value: Float, weight: Float)] = []
            posEntries.reserveCapacity(confAnchorFaces.count)
            let dim = centF.count
            let vLen = vDSP_Length(dim)
            var baseSum = [Float](repeating: 0, count: dim)
            vDSP_vadd(trained.posSum, 1, trained.negDelta, 1, &baseSum, 1, vLen)
            var looBuf = [Float](repeating: 0, count: dim)

            for (idx, f) in confAnchorFaces.enumerated() {
                let otherProtos = prototypes.filter { $0.id != f.id }
                let otherConfAnchors = confirmedAnchors.filter { $0.id != f.id }
                var looCent = centF
                if confAnchorFaces.count >= 3,
                   let fv = f.featureVec, fv.count == dim,
                   let wf = trained.faceWeights[f.id] {
                    var negW = -wf
                    vDSP_vsma(fv, 1, &negW, baseSum, 1, &looBuf, 1, vLen)
                    if let normalized = Self.l2Normalize(looBuf) {
                        looCent = normalized
                    }
                }
                let looSubs: [[Float]]
                if let fv = f.featureVec, subCentroids.count > 1 {
                    let filtered = subCentroids.filter { cosineDistance(fv, $0) >= 0.03 }
                    looSubs = filtered.isEmpty ? subCentroids : filtered
                } else {
                    looSubs = subCentroids
                }
                let d = Self.prototypeDistance(
                    face: f,
                    centroidFeature: looCent,
                    subCentroids: looSubs,
                    prototypes: otherProtos.isEmpty ? prototypes : otherProtos,
                    confirmedAnchors: otherConfAnchors,
                    referenceIDs: refSet.subtracting([f.id]),
                    confirmedIDs: confirmedSet.subtracting([f.id])
                )
                posEntries.append((value: d, weight: confBurstWeights[idx]))
            }
            let q: Float = confAnchorFaces.count >= 3 ? 0.90 : 0.88
            posP88 = Self.weightedQuantile(posEntries, q: q)
        } else if confAnchorFaces.count == 1 {
            let f0 = confAnchorFaces[0]
            let otherAnchors = anchorFaces.filter { $0.id != f0.id }
            if !otherAnchors.isEmpty,
               let otherCent = weightedCentroid(faces: otherAnchors, weights: otherAnchors.map { _ in Float(1.0) }) {
                let otherProtos = selectDiversePrototypes(from: otherAnchors, refSet: [], confirmedSet: [], limit: 12)
                let d0 = Self.prototypeDistance(
                    face: f0,
                    centroidFeature: otherCent,
                    subCentroids: [],
                    prototypes: otherProtos,
                    referenceIDs: [],
                    confirmedIDs: []
                )
                singleConfirmDist = d0
            }
        }

        return KnownBaseModel(
            id: pid,
            refSet: refSet,
            confirmedSet: confirmedSet,
            rejectedSet: rejectedSet,
            harvestedIDs: harvestedIDs,
            anchors: prototypes,
            confirmedAnchors: confirmedAnchors,
            rejectedFaces: rejectedFaces,
            centroidF: centF,
            subCentroids: subCentroids,
            minProtoDot: minProtoDot,
            maxProtoSin: maxProtoSin,
            posP88: posP88,
            singleConfirmDist: singleConfirmDist,
            minNegDist: minNegDist,
            robustNegDist: robustNegDist,
            minCompetitorDist: minCompetitorDist,
            posSpread: posSpread,
            confAnchorCount: confAnchorFaces.count,
            dataLimits: dataLimits,
            hasMetricWeights: space.metricWeights != nil,
            signature: specSignature(for: spec, hasRootFallback: facesByID[pid] != nil),
            otherSeedHash: otherSeedHash
        )
    }

    private static func finalizeKnownModel(base: KnownBaseModel, cal: PersonCalibration) -> KnownModel {
        let baseAccept = cal.acceptThreshold
        var effectiveAccept = baseAccept
        let posP88 = base.posP88 ?? base.singleConfirmDist ?? baseAccept
        let calibEvents = base.confAnchorCount + base.rejectedFaces.count

        if cal.isDynamicThresholdEnabled {
            let safeNegMargin = base.robustNegDist
            let safeCompMargin = base.minCompetitorDist
            let safetyCeiling = min(safeNegMargin - 0.020, safeCompMargin - 0.032)

            if calibEvents >= 1 {
                let calibStrength = min(1.0, 0.25 + 0.20 * Float(calibEvents))
                let observedPos = base.posP88 ?? base.singleConfirmDist
                if let observedPos, observedPos > baseAccept - 0.015, safetyCeiling > observedPos + 0.015 {
                    let maxBoost: Float = base.dataLimits.diversityScore >= 0.58 ? 0.082 : 0.068
                    let expandedTarget = min(0.62, min(baseAccept + maxBoost, observedPos + 0.026))
                    effectiveAccept = baseAccept * (1.0 - calibStrength) + expandedTarget * calibStrength
                } else if base.confAnchorCount >= 2 && baseAccept >= 0.47 && safetyCeiling > baseAccept + 0.020 {
                    let maxBonus: Float = base.rejectedFaces.isEmpty ? (base.dataLimits.diversityScore >= 0.6 ? 0.026 : 0.018) : 0.012
                    let gentleBonus = min(0.62, min(baseAccept + 0.082, baseAccept + maxBonus * calibStrength))
                    effectiveAccept = max(effectiveAccept, gentleBonus)
                }
            } else if base.dataLimits.diversityScore >= 0.62 && safetyCeiling > baseAccept + 0.030 {
                // Diverse multi-pose/video cluster with clear headroom gets a gentle expansion.
                let gentleBonus = min(0.60, baseAccept + Float(base.dataLimits.diversityScore - 0.55) * 0.045)
                effectiveAccept = max(effectiveAccept, gentleBonus)
            }

            // Dynamic tightening when lookalikes, rejections, competing people, or tight uniform clusters require caution.
            if base.robustNegDist < effectiveAccept + 0.055 {
                let maxDrop: Float = base.rejectedFaces.count >= 3 ? 0.055 : 0.038
                let safeCeiling = max(0.35, base.robustNegDist - 0.018)
                let maxDropFloor = max(0.35, baseAccept - maxDrop)
                let floorBound = max(maxDropFloor, min(posP88 + 0.005, max(0.35, baseAccept - 0.055)))
                effectiveAccept = max(min(effectiveAccept, safeCeiling), floorBound)
            }

            if base.minCompetitorDist < 0.56 {
                let compCeiling = max(0.36, base.minCompetitorDist - 0.042)
                let maxCompDrop = max(0.36, baseAccept - 0.032)
                let floorBound = max(maxCompDrop, min(posP88 + 0.004, baseAccept - 0.01))
                effectiveAccept = max(min(effectiveAccept, compCeiling), floorBound)
            }

            if base.dataLimits.maxReferenceAnchors <= 6 && base.posSpread < 0.145 && calibEvents == 0 {
                effectiveAccept = max(0.38, effectiveAccept - 0.015)
            }
        }

        let effectiveDoubtUpper: Float
        if base.robustNegDist < Float.greatestFiniteMagnitude {
            effectiveDoubtUpper = min(effectiveAccept + 0.065, max(effectiveAccept + 0.028, base.robustNegDist - 0.006))
        } else {
            effectiveDoubtUpper = effectiveAccept + 0.065
        }

        var positiveAnchors = base.confirmedAnchors
        var seenPosIDs = Set(positiveAnchors.map(\.id))
        for p in base.anchors where !seenPosIDs.contains(p.id) {
            positiveAnchors.append(p)
            seenPosIDs.insert(p.id)
        }

        let thresholdAdjustment = effectiveAccept - baseAccept
        var summaryParts: [String] = []
        if base.confAnchorCount > 0 { summaryParts.append("\(base.confAnchorCount) confirmed") }
        if !base.rejectedFaces.isEmpty { summaryParts.append("\(base.rejectedFaces.count) rejected") }
        summaryParts.append("\(base.anchors.count)/\(base.dataLimits.maxPrototypes) prototypes")
        if base.subCentroids.count > 1 { summaryParts.append("\(base.subCentroids.count) modes") }
        if base.hasMetricWeights { summaryParts.append("metric adapted") }
        let boundaryPct = Int(((1.0 - effectiveAccept) * 100).rounded())
        let adjPct = Int(((-thresholdAdjustment) * 100).rounded())
        if cal.isDynamicThresholdEnabled && abs(adjPct) >= 1 {
            let sign = adjPct > 0 ? "+\(adjPct)% stricter" : "\(abs(adjPct))% broader"
            summaryParts.append("gate \(boundaryPct)% (\(sign))")
        } else {
            summaryParts.append("match gate \(boundaryPct)%")
        }
        let summary = (cal.isCalibrated || cal.isDynamicThresholdEnabled) ? summaryParts.joined(separator: " • ") : nil

        return KnownModel(
            id: base.id,
            cal: cal,
            refSet: base.refSet,
            confirmedSet: base.confirmedSet,
            rejectedSet: base.rejectedSet,
            skippedSet: Set(cal.skippedFaceIDs),
            anchors: base.anchors,
            confirmedAnchors: base.confirmedAnchors,
            positiveAnchors: positiveAnchors,
            rejectedFaces: base.rejectedFaces,
            centroidF: base.centroidF,
            subCentroids: base.subCentroids,
            minProtoDot: base.minProtoDot,
            maxProtoSin: base.maxProtoSin,
            effectiveAccept: effectiveAccept,
            effectiveDoubtUpper: effectiveDoubtUpper,
            thresholdAdjustment: thresholdAdjustment,
            dataLimits: base.dataLimits,
            summary: summary
        )
    }

    private func buildKnownModels(
        from space: FaceSpace,
        cacheResult: Bool = true
    ) -> (models: [KnownModel], baseModels: [String: KnownBaseModel], claimedByKnown: Set<String>) {
        let validCache: [String: KnownBaseModel]?
        if let cached = knownModelsCache,
           cached.existingItemIDs == space.existingItemIDs,
           cached.rawFaceCount == data.faces.count,
           cached.scannedCount == data.scanned.count,
           cached.metricWeights == space.metricWeights {
            validCache = cached.baseModelsByID
        } else {
            validCache = nil
        }

        var seedsBySpecID: [String: [FaceRecord]] = [:]
        var seedCentroidsBySpecID: [String: [Float]] = [:]
        var allSeedIDs = Set<String>()
        for spec in space.knownSpecs {
            var seeds: [FaceRecord] = spec.confirmedSet.compactMap { space.facesByID[$0] }
            if spec.confirmedSet.count < 3,
               let root = space.facesByID[spec.id],
               !spec.rejectedSet.contains(spec.id),
               !spec.confirmedSet.contains(spec.id) {
                seeds.append(root)
            }
            seedsBySpecID[spec.id] = seeds
            for s in seeds { allSeedIDs.insert(s.id) }
            if let sc = Self.weightedCentroid(faces: seeds, weights: seeds.map { _ in Float(1.0) }) {
                seedCentroidsBySpecID[spec.id] = sc
            }
        }

        var baseModelsByID: [String: KnownBaseModel] = [:]
        baseModelsByID.reserveCapacity(space.knownSpecs.count)
        var knownModels: [KnownModel] = []
        knownModels.reserveCapacity(space.knownSpecs.count)
        var claimedByKnown = Set<String>()

        for spec in space.knownSpecs {
            let sig = Self.specSignature(for: spec, hasRootFallback: space.facesByID[spec.id] != nil)
            var otherSeedTokens: [String] = []
            for other in space.knownSpecs where other.id != spec.id {
                otherSeedTokens.append(other.id)
                otherSeedTokens.append(contentsOf: other.confirmedSet.sorted())
            }
            let otherHash = Self.fnv1aHash(otherSeedTokens)

            let base: KnownBaseModel?
            if let cachedBase = validCache?[spec.id],
               cachedBase.signature == sig,
               cachedBase.otherSeedHash == otherHash {
                base = cachedBase
            } else {
                let seeds = seedsBySpecID[spec.id] ?? []
                var otherSeedVecs: [[Float]] = []
                var otherCentroids: [[Float]] = []
                for other in space.knownSpecs where other.id != spec.id {
                    if let otherSeeds = seedsBySpecID[other.id] {
                        for f in otherSeeds {
                            if let v = f.featureVec { otherSeedVecs.append(v) }
                        }
                    }
                    if let oc = seedCentroidsBySpecID[other.id] {
                        otherCentroids.append(oc)
                    }
                }
                base = Self.buildBaseModel(
                    for: spec,
                    seedAnchors: seeds,
                    otherSeedVecs: otherSeedVecs,
                    otherCentroids: otherCentroids,
                    allSeedIDs: allSeedIDs,
                    otherSeedHash: otherHash,
                    in: space
                )
            }
            guard let base else { continue }
            baseModelsByID[spec.id] = base
            knownModels.append(Self.finalizeKnownModel(base: base, cal: spec.cal))
            claimedByKnown.formUnion(spec.confirmedSet)
        }

        if cacheResult {
            knownModelsCache = KnownModelsCache(
                existingItemIDs: space.existingItemIDs,
                rawFaceCount: data.faces.count,
                scannedCount: data.scanned.count,
                metricWeights: space.metricWeights,
                baseModelsByID: baseModelsByID
            )
        }

        return (knownModels, baseModelsByID, claimedByKnown)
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
                if bestPosProto < Float.greatestFiniteMagnitude, minRej < bestPosProto + 0.015 {
                    let excess = min(0.06, (bestPosProto + 0.015) - minRej)
                    d += excess * 1.6
                }
            }
        }
        return d
    }

    private static func buildBridgeAnchors(
        confirmedAnchors: [FaceRecord],
        cleanMembers: [(face: FaceRecord, dist: Float)],
        acceptT: Float,
        limit: Int = 96
    ) -> [FaceRecord] {
        let effectiveLimit = max(limit, 160)
        let reservedForClean = min(56, max(32, effectiveLimit / 3))
        let confirmedCap = max(24, effectiveLimit - reservedForClean)

        var anchors: [FaceRecord] = []
        anchors.reserveCapacity(min(effectiveLimit, confirmedAnchors.count + cleanMembers.count))
        var seenIDs = Set<String>()

        for f in confirmedAnchors where f.featureVec != nil {
            guard anchors.count < confirmedCap else { break }
            if anchors.count >= 20, let fv = f.featureVec {
                var tooClose = false
                for a in anchors {
                    guard let av = a.featureVec else { continue }
                    if cosineDistance(fv, av) < 0.060 {
                        tooClose = true
                        break
                    }
                }
                if tooClose { continue }
            }
            if seenIDs.insert(f.id).inserted {
                anchors.append(f)
            }
        }

        let sortedClean = cleanMembers
            .filter { $0.dist <= acceptT - 0.015 && !seenIDs.contains($0.face.id) && $0.face.featureVec != nil }
            .sorted { $0.dist < $1.dist }
        for entry in sortedClean {
            guard let fv = entry.face.featureVec else { continue }
            var tooClose = false
            for a in anchors {
                guard let av = a.featureVec else { continue }
                if cosineDistance(fv, av) < 0.060 {
                    tooClose = true
                    break
                }
            }
            if !tooClose {
                anchors.append(entry.face)
                seenIDs.insert(entry.face.id)
                if anchors.count >= effectiveLimit { break }
            }
        }
        return anchors
    }

    private static func canBridgePromote(
        face: FaceRecord,
        candidateDist: Float,
        acceptT: Float,
        doubtUpper: Float,
        hasCompetitor: Bool,
        poseBlocked: Bool,
        rejectedFaces: [FaceRecord],
        frontierAnchors: [FaceRecord],
        allAnchors: [FaceRecord]? = nil,
        corroboratedOnly: Bool = false
    ) -> Float? {
        guard !poseBlocked, !hasCompetitor, candidateDist <= doubtUpper, !frontierAnchors.isEmpty,
              let fv = face.featureVec else { return nil }

        var bestMemD = Float.greatestFiniteMagnitude
        var secondMemD = Float.greatestFiniteMagnitude
        for anchor in frontierAnchors {
            guard let av = anchor.featureVec else { continue }
            let d = cosineDistance(fv, av)
            if d < bestMemD {
                secondMemD = bestMemD
                bestMemD = d
            } else if d < secondMemD {
                secondMemD = d
            }
        }

        if corroboratedOnly, let allAnchors, allAnchors.count > frontierAnchors.count {
            var poolBest = Float.greatestFiniteMagnitude
            var poolSecond = Float.greatestFiniteMagnitude
            for anchor in allAnchors {
                guard let av = anchor.featureVec else { continue }
                let d = cosineDistance(fv, av)
                if d < poolBest {
                    poolSecond = poolBest
                    poolBest = d
                } else if d < poolSecond {
                    poolSecond = d
                }
            }
            secondMemD = min(secondMemD, poolSecond)
        }

        let inWindow = candidateDist <= min(doubtUpper, acceptT + 0.068)
        let passes: Bool
        if corroboratedOnly {
            passes = (inWindow && bestMemD <= 0.335 && secondMemD <= 0.380) || bestMemD <= 0.250
        } else {
            let isLocalBridge = inWindow && (bestMemD <= 0.305 || (bestMemD <= 0.355 && secondMemD <= 0.390))
            let isNearCloneBridge = bestMemD <= 0.240
            passes = isLocalBridge || isNearCloneBridge
        }
        guard passes else { return nil }

        if !rejectedFaces.isEmpty {
            let minRej = minRejectedDistance(to: face, rejectedFaces: rejectedFaces)
            let reqMargin = min(bestMemD + 0.105, acceptT + 0.045)
            if minRej < reqMargin {
                return nil
            }
        }
        return min(candidateDist, max(bestMemD, acceptT - 0.020))
    }

    private static func isReliableBridgeExpansionFace(
        _ face: FaceRecord,
        acceptT: Float,
        rejectedFaces: [FaceRecord]
    ) -> Bool {
        guard (face.quality ?? 0.4) >= 0.16,
              abs(face.yaw ?? 0) < 0.80,
              (face.minFacePixels ?? 40) >= 28,
              face.featureVec != nil else { return false }
        if !rejectedFaces.isEmpty {
            let minRej = minRejectedDistance(to: face, rejectedFaces: rejectedFaces)
            if minRej < acceptT + 0.055 { return false }
        }
        return true
    }

    private static func deduplicateDoubts(
        _ orderedDoubts: [DoubtMatch],
        facesByID: [String: FaceRecord]
    ) -> [DoubtMatch] {
        guard orderedDoubts.count > 1 else { return orderedDoubts }
        var kept: [DoubtMatch] = []
        kept.reserveCapacity(orderedDoubts.count)
        var keptVecs: [[Float]?] = []
        keptVecs.reserveCapacity(orderedDoubts.count)

        for doubt in orderedDoubts {
            let fv = facesByID[doubt.faceID]?.featureVec
            var duplicate = false
            for (idx, existing) in kept.enumerated() {
                if doubt.itemID == existing.itemID {
                    if doubt.frameTime != nil || existing.frameTime != nil {
                        duplicate = true
                        break
                    }
                    if let fv, let ev = keptVecs[idx], cosineDistance(fv, ev) <= 0.28 {
                        duplicate = true
                        break
                    }
                }
                if let fv, let ev = keptVecs[idx], cosineDistance(fv, ev) <= 0.14 {
                    duplicate = true
                    break
                }
            }
            if !duplicate {
                kept.append(doubt)
                keptVecs.append(fv)
            }
        }
        return kept
    }

    private static func makePerson(
        model: KnownModel,
        members rawMembers: [(face: FaceRecord, dist: Float)],
        doubts rawDoubts: [DoubtMatch],
        facesByID: [String: FaceRecord],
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
                frameTime: entry.face.frameTime,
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

        let inGroupDoubtIDs = Set(rawDoubts.lazy.filter(\.isCurrentlyInGroup).map(\.faceID))
        let cleanMemberItemIDs = Set(rawMembers.lazy.filter { !inGroupDoubtIDs.contains($0.face.id) }.map(\.face.itemID))
        let filteredDoubts = rawDoubts.filter { doubt in
            guard cleanMemberItemIDs.contains(doubt.itemID) else { return true }
            return doubt.isCurrentlyInGroup && doubt.frameTime == nil && doubt.distance <= 0.25
        }

        // Active-learning order: prioritize high-value borderline & competing-person doubts near the gate first.
        let acceptT = model.effectiveAccept
        let prioritized = filteredDoubts.sorted { a, b in
            let ua = abs(a.distance - acceptT) - (a.competingPersonID != nil ? 0.025 : 0)
            let ub = abs(b.distance - acceptT) - (b.competingPersonID != nil ? 0.025 : 0)
            if abs(ua - ub) > 1e-4 { return ua < ub }
            return a.distance < b.distance
        }
        let doubts = Self.deduplicateDoubts(prioritized, facesByID: facesByID)

        return Person(
            id: model.id,
            name: name,
            itemIDs: itemIDs,
            repItemID: rep.itemID,
            repRect: rep.paddedRect,
            repFrameTime: rep.frameTime,
            members: memberModels,
            doubts: doubts,
            calibration: model.cal,
            effectiveAcceptThreshold: model.effectiveAccept,
            thresholdAdjustment: model.thresholdAdjustment,
            dataLimits: model.dataLimits,
            modelSummary: model.summary
        )
    }

    /// Fast single-person recalibration while calibrating: reuses cached face embeddings, Fisher metric,
    /// and base person models, avoids Phase 2 unknown clustering, and enforces same-frame mutual exclusivity.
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

        var (knownModels, _, claimedByKnown) = buildKnownModels(from: space, cacheResult: overrideCalibration == nil)
        guard let targetIdx = knownModels.firstIndex(where: { $0.id == pid }) else { return nil }
        let targetModel = knownModels[targetIdx]

        var targetMembers: [(face: FaceRecord, dist: Float)] = []
        var targetClaimedFrames = Set<String>()
        var targetDoubts: [DoubtMatch] = []

        for model in knownModels {
            if model.id == targetModel.id {
                for fid in model.confirmedSet {
                    if let f = space.facesByID[fid] {
                        let d = Self.prototypeDistance(
                            face: f,
                            centroidFeature: model.centroidF,
                            subCentroids: model.subCentroids,
                            prototypes: model.anchors,
                            confirmedAnchors: model.confirmedAnchors,
                            referenceIDs: model.refSet,
                            confirmedIDs: model.confirmedSet
                        )
                        targetMembers.append((f, min(d, 0.22)))
                        targetClaimedFrames.insert(Self.frameKey(for: f))
                    }
                }
                if model.confirmedSet.isEmpty,
                   let root = space.facesByID[model.id],
                   !model.rejectedSet.contains(model.id) {
                    claimedByKnown.insert(root.id)
                    targetMembers.append((root, 0.16))
                    targetClaimedFrames.insert(Self.frameKey(for: root))
                }
            } else if model.confirmedSet.isEmpty,
                      let root = space.facesByID[model.id],
                      !model.rejectedSet.contains(model.id) {
                claimedByKnown.insert(root.id)
            }
        }

        struct TargetCandidate {
            let face: FaceRecord
            let dist: Float
            let yaw: Float
            let quality: Float
            let minPx: Float
            let betterCount: Int
            let competingID: String?
            let competingMargin: Float
            let competingDist: Float
            let bestOtherAccepted: Bool
            let bestOtherID: String?
        }

        var candidates: [TargetCandidate] = []
        for face in space.faces where !claimedByKnown.contains(face.id) {
            guard !targetModel.rejectedSet.contains(face.id) else { continue }
            guard let rawDist = Self.fastPrototypeDistance(
                face: face,
                centroidFeature: targetModel.centroidF,
                subCentroids: targetModel.subCentroids,
                prototypes: targetModel.anchors,
                confirmedAnchors: targetModel.confirmedAnchors,
                referenceIDs: targetModel.refSet,
                confirmedIDs: targetModel.confirmedSet,
                minProtoDot: targetModel.minProtoDot,
                maxProtoSin: targetModel.maxProtoSin,
                maxRelevantDist: targetModel.effectiveDoubtUpper
            ) else { continue }

            let d = Self.applyNegativeRepulsion(
                baseDistance: rawDist,
                face: face,
                rejectedFaces: targetModel.rejectedFaces,
                positiveAnchors: targetModel.positiveAnchors
            )
            guard d <= targetModel.effectiveDoubtUpper else { continue }

            let otherCutoff = d + 0.045
            var betterCount = 0
            var bestOther: (idx: Int, dist: Float)?
            var closestAtOrAboveTarget: (idx: Int, dist: Float)?

            for (oi, om) in knownModels.enumerated() where oi != targetIdx {
                guard !om.rejectedSet.contains(face.id) else { continue }
                guard let omRaw = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: om.centroidF,
                    subCentroids: om.subCentroids,
                    prototypes: om.anchors,
                    confirmedAnchors: om.confirmedAnchors,
                    referenceIDs: om.refSet,
                    confirmedIDs: om.confirmedSet,
                    minProtoDot: om.minProtoDot,
                    maxProtoSin: om.maxProtoSin,
                    maxRelevantDist: otherCutoff
                ) else { continue }

                let od = Self.applyNegativeRepulsion(
                    baseDistance: omRaw,
                    face: face,
                    rejectedFaces: om.rejectedFaces,
                    positiveAnchors: om.positiveAnchors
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
            let second = closestAtOrAboveTarget
            let marginToSecond = (second?.dist ?? 2.0) - d
            let competingDist = second?.dist ?? Float.greatestFiniteMagnitude
            let competingID: String? = (second != nil && marginToSecond < 0.045) ? knownModels[second!.idx].id : nil

            var bestOtherAccepted = false
            var bestOtherID: String? = nil
            if let bestOther {
                let m1 = knownModels[bestOther.idx]
                let poseBlocked1 = !m1.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
                bestOtherAccepted = !poseBlocked1 && bestOther.dist <= m1.effectiveAccept
                bestOtherID = m1.id
            }

            candidates.append(TargetCandidate(
                face: face, dist: d, yaw: yaw, quality: quality, minPx: minPx,
                betterCount: betterCount, competingID: competingID,
                competingMargin: marginToSecond,
                competingDist: competingDist,
                bestOtherAccepted: bestOtherAccepted, bestOtherID: bestOtherID
            ))
        }

        // Process closest matches first so each frame claims at most its best matching face for this person.
        candidates.sort { $0.dist < $1.dist }

        let acceptT = targetModel.effectiveAccept
        var deferredCandidates: [TargetCandidate] = []
        for cand in candidates {
            let fkey = Self.frameKey(for: cand.face)
            if targetClaimedFrames.contains(fkey) { continue }

            let poseBlocked = !targetModel.cal.includeSideProfiles && (cand.yaw > 0.65 || cand.quality < 0.16)
            if cand.betterCount == 0 && !poseBlocked && cand.dist <= acceptT {
                targetClaimedFrames.insert(fkey)
                targetMembers.append((cand.face, cand.dist))
                let nearestProto = Self.nearestPrototypeDistance(
                    to: cand.face,
                    in: targetModel.anchors,
                    confirmedAnchors: targetModel.confirmedAnchors
                )
                let minRej = Self.minRejectedDistance(to: cand.face, rejectedFaces: targetModel.rejectedFaces)
                let borderline = Self.isBorderlineMatch(
                    distance: cand.dist,
                    acceptT: acceptT,
                    nearestProtoDist: nearestProto,
                    competingID: cand.competingID,
                    competingMargin: cand.competingMargin,
                    competingDist: cand.competingDist,
                    minRejDist: minRej,
                    quality: cand.quality,
                    minPx: cand.minPx
                )
                if borderline && !targetModel.skippedSet.contains(cand.face.id) {
                    targetDoubts.append(DoubtMatch(
                        faceID: cand.face.id, itemID: cand.face.itemID, faceRect: cand.face.paddedRect,
                        frameTime: cand.face.frameTime,
                        distance: cand.dist,
                        confidence: Self.confidencePercent(distance: cand.dist, threshold: acceptT),
                        reason: Self.doubtReason(
                            distance: cand.dist, threshold: acceptT,
                            yaw: cand.yaw, quality: cand.quality, minPx: cand.minPx,
                            competingName: cand.competingID.flatMap { data.names[$0] },
                            inGroup: true
                        ),
                        isCurrentlyInGroup: true, competingPersonID: cand.competingID
                    ))
                }
            } else {
                deferredCandidates.append(cand)
            }
        }

        // Iterative multi-hop corroborated bridge promotion from cleanly accepted members.
        let initialBridgeAnchors = Self.buildBridgeAnchors(
            confirmedAnchors: targetModel.confirmedAnchors,
            cleanMembers: targetMembers,
            acceptT: acceptT,
            limit: targetModel.dataLimits.maxConfirmedAnchors
        )
        var allBridgeAnchors = initialBridgeAnchors
        var frontierAnchors = initialBridgeAnchors
        var remainingDeferred = deferredCandidates

        for hop in 0..<3 {
            guard !frontierAnchors.isEmpty, !remainingDeferred.isEmpty else { break }
            var nextFrontier: [FaceRecord] = []
            var nextDeferred: [TargetCandidate] = []
            let corroboratedOnly = hop > 0

            for cand in remainingDeferred {
                let fkey = Self.frameKey(for: cand.face)
                if targetClaimedFrames.contains(fkey) { continue }

                if cand.betterCount == 0 {
                    let poseBlocked = !targetModel.cal.includeSideProfiles && (cand.yaw > 0.65 || cand.quality < 0.16)
                    let closeCompetitor = cand.competingID != nil
                        && (cand.competingMargin < 0.032 || cand.competingDist <= acceptT + 0.025)
                    if let promotedDist = Self.canBridgePromote(
                        face: cand.face,
                        candidateDist: cand.dist,
                        acceptT: acceptT,
                        doubtUpper: targetModel.effectiveDoubtUpper,
                        hasCompetitor: closeCompetitor,
                        poseBlocked: poseBlocked,
                        rejectedFaces: targetModel.rejectedFaces,
                        frontierAnchors: frontierAnchors,
                        allAnchors: allBridgeAnchors,
                        corroboratedOnly: corroboratedOnly
                    ) {
                        targetClaimedFrames.insert(fkey)
                        targetMembers.append((cand.face, promotedDist))
                        if Self.isReliableBridgeExpansionFace(cand.face, acceptT: acceptT, rejectedFaces: targetModel.rejectedFaces) {
                            nextFrontier.append(cand.face)
                        }
                        continue
                    }
                }
                nextDeferred.append(cand)
            }

            remainingDeferred = nextDeferred
            if nextFrontier.isEmpty { break }
            allBridgeAnchors.append(contentsOf: nextFrontier)
            frontierAnchors = nextFrontier
        }

        for cand in remainingDeferred {
            let fkey = Self.frameKey(for: cand.face)
            if targetClaimedFrames.contains(fkey) { continue }

            if cand.betterCount == 0 {
                if !targetModel.skippedSet.contains(cand.face.id) {
                    targetDoubts.append(DoubtMatch(
                        faceID: cand.face.id, itemID: cand.face.itemID, faceRect: cand.face.paddedRect,
                        frameTime: cand.face.frameTime,
                        distance: cand.dist,
                        confidence: Self.confidencePercent(distance: cand.dist, threshold: acceptT),
                        reason: Self.doubtReason(
                            distance: cand.dist, threshold: acceptT,
                            yaw: cand.yaw, quality: cand.quality, minPx: cand.minPx,
                            competingName: cand.competingID.flatMap { data.names[$0] },
                            inGroup: false
                        ),
                        isCurrentlyInGroup: false, competingPersonID: cand.competingID
                    ))
                }
            } else if !cand.bestOtherAccepted,
                      !targetModel.skippedSet.contains(cand.face.id),
                      let otherID = cand.bestOtherID {
                targetDoubts.append(DoubtMatch(
                    faceID: cand.face.id, itemID: cand.face.itemID, faceRect: cand.face.paddedRect,
                    frameTime: cand.face.frameTime,
                    distance: cand.dist,
                    confidence: Self.confidencePercent(distance: cand.dist, threshold: acceptT),
                    reason: Self.doubtReason(
                        distance: cand.dist, threshold: acceptT,
                        yaw: cand.yaw, quality: cand.quality, minPx: cand.minPx,
                        competingName: data.names[otherID],
                        inGroup: false
                    ),
                    isCurrentlyInGroup: false, competingPersonID: otherID
                ))
            }
        }

        return Self.makePerson(
            model: targetModel,
            members: targetMembers,
            doubts: targetDoubts,
            facesByID: space.facesByID,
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

        var (knownModels, _, claimedByKnown) = buildKnownModels(from: space, cacheResult: true)

        var knownMembers: [String: [(face: FaceRecord, dist: Float)]] = [:]
        var knownDoubts: [String: [DoubtMatch]] = [:]
        var claimedFramesByPerson: [String: Set<String>] = [:]

        for model in knownModels {
            for fid in model.confirmedSet {
                if let f = facesByID[fid] {
                    let d = Self.prototypeDistance(
                        face: f,
                        centroidFeature: model.centroidF,
                        subCentroids: model.subCentroids,
                        prototypes: model.anchors,
                        confirmedAnchors: model.confirmedAnchors,
                        referenceIDs: model.refSet,
                        confirmedIDs: model.confirmedSet
                    )
                    knownMembers[model.id, default: []].append((f, min(d, 0.22)))
                    claimedFramesByPerson[model.id, default: []].insert(Self.frameKey(for: f))
                }
            }
            if model.confirmedSet.isEmpty, let root = facesByID[model.id], !model.rejectedSet.contains(model.id) {
                claimedByKnown.insert(root.id)
                knownMembers[model.id, default: []].append((root, 0.16))
                claimedFramesByPerson[model.id, default: []].insert(Self.frameKey(for: root))
            }
        }

        // Phase 1: Match remaining faces against known people, best-first with same-frame mutual exclusivity.
        let globalMaxDoubtUpper = knownModels.map(\.effectiveDoubtUpper).max() ?? 0.65
        let phase1Cutoff = globalMaxDoubtUpper + 0.045
        var scoredFaces: [(face: FaceRecord, scores: [(idx: Int, dist: Float)], bestDist: Float)] = []
        scoredFaces.reserveCapacity(faces.count)
        var remainingFaces: [FaceRecord] = []
        remainingFaces.reserveCapacity(faces.count)

        for face in faces where !claimedByKnown.contains(face.id) {
            var scores: [(idx: Int, dist: Float)] = []
            for (idx, model) in knownModels.enumerated() {
                guard !model.rejectedSet.contains(face.id) else { continue }
                guard let rawD = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: model.centroidF,
                    subCentroids: model.subCentroids,
                    prototypes: model.anchors,
                    confirmedAnchors: model.confirmedAnchors,
                    referenceIDs: model.refSet,
                    confirmedIDs: model.confirmedSet,
                    minProtoDot: model.minProtoDot,
                    maxProtoSin: model.maxProtoSin,
                    maxRelevantDist: phase1Cutoff
                ) else { continue }
                let d = Self.applyNegativeRepulsion(
                    baseDistance: rawD,
                    face: face,
                    rejectedFaces: model.rejectedFaces,
                    positiveAnchors: model.positiveAnchors
                )
                scores.append((idx, d))
            }
            if scores.isEmpty {
                remainingFaces.append(face)
                continue
            }
            scores.sort { $0.dist < $1.dist }
            scoredFaces.append((face, scores, scores[0].dist))
        }

        scoredFaces.sort {
            if $0.bestDist != $1.bestDist { return $0.bestDist < $1.bestDist }
            return $0.face.id < $1.face.id
        }

        var deferredEntries: [(face: FaceRecord, scores: [(idx: Int, dist: Float)], bestDist: Float)] = []
        deferredEntries.reserveCapacity(scoredFaces.count / 4)

        for entry in scoredFaces {
            let face = entry.face
            let fkey = Self.frameKey(for: face)
            let eligibleScores = entry.scores.filter { !(claimedFramesByPerson[knownModels[$0.idx].id]?.contains(fkey) ?? false) }
            guard let best = eligibleScores.first else {
                remainingFaces.append(face)
                continue
            }

            let model = knownModels[best.idx]
            let second = eligibleScores.dropFirst().first
            let marginToSecond = (second?.dist ?? 2.0) - best.dist
            let yaw = abs(face.yaw ?? 0)
            let quality = face.quality ?? 0.5
            let minPx = face.minFacePixels ?? 40
            let acceptT = model.effectiveAccept

            let poseBlocked = !model.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
            let competingDist = second?.dist ?? Float.greatestFiniteMagnitude
            let competingID: String? = (second != nil && marginToSecond < 0.045) ? knownModels[second!.idx].id : nil

            if !poseBlocked && best.dist <= acceptT {
                claimedFramesByPerson[model.id, default: []].insert(fkey)
                knownMembers[model.id, default: []].append((face, best.dist))
                let nearestProto = Self.nearestPrototypeDistance(
                    to: face,
                    in: model.anchors,
                    confirmedAnchors: model.confirmedAnchors
                )
                let minRej = Self.minRejectedDistance(to: face, rejectedFaces: model.rejectedFaces)
                let borderline = Self.isBorderlineMatch(
                    distance: best.dist,
                    acceptT: acceptT,
                    nearestProtoDist: nearestProto,
                    competingID: competingID,
                    competingMargin: marginToSecond,
                    competingDist: competingDist,
                    minRejDist: minRej,
                    quality: quality,
                    minPx: minPx
                )
                if borderline && !model.skippedSet.contains(face.id) {
                    let reason = Self.doubtReason(distance: best.dist, threshold: acceptT,
                                                  yaw: yaw, quality: quality, minPx: minPx,
                                                  competingName: competingID.flatMap { data.names[$0] },
                                                  inGroup: true)
                    knownDoubts[model.id, default: []].append(DoubtMatch(
                        faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                        frameTime: face.frameTime,
                        distance: best.dist,
                        confidence: Self.confidencePercent(distance: best.dist, threshold: acceptT),
                        reason: reason, isCurrentlyInGroup: true, competingPersonID: competingID
                    ))
                }
            } else {
                deferredEntries.append(entry)
            }
        }

        // Iterative multi-hop corroborated bridge promotion from cleanly accepted members across all known people.
        var allBridgeAnchorsByPerson: [String: [FaceRecord]] = [:]
        allBridgeAnchorsByPerson.reserveCapacity(knownModels.count)
        var frontierAnchorsByPerson: [String: [FaceRecord]] = [:]
        frontierAnchorsByPerson.reserveCapacity(knownModels.count)
        for model in knownModels {
            let initial = Self.buildBridgeAnchors(
                confirmedAnchors: model.confirmedAnchors,
                cleanMembers: knownMembers[model.id] ?? [],
                acceptT: model.effectiveAccept,
                limit: model.dataLimits.maxConfirmedAnchors
            )
            allBridgeAnchorsByPerson[model.id] = initial
            frontierAnchorsByPerson[model.id] = initial
        }

        var remainingDeferred = deferredEntries
        for hop in 0..<3 {
            guard !remainingDeferred.isEmpty else { break }
            var nextFrontierByPerson: [String: [FaceRecord]] = [:]
            var nextDeferred: [(face: FaceRecord, scores: [(idx: Int, dist: Float)], bestDist: Float)] = []
            nextDeferred.reserveCapacity(remainingDeferred.count)
            let corroboratedOnly = hop > 0

            for entry in remainingDeferred {
                let face = entry.face
                let fkey = Self.frameKey(for: face)
                let eligibleScores = entry.scores.filter { !(claimedFramesByPerson[knownModels[$0.idx].id]?.contains(fkey) ?? false) }
                guard let best = eligibleScores.first else {
                    remainingFaces.append(face)
                    continue
                }

                let model = knownModels[best.idx]
                let second = eligibleScores.dropFirst().first
                let marginToSecond = (second?.dist ?? 2.0) - best.dist
                let competingDist = second?.dist ?? Float.greatestFiniteMagnitude
                let yaw = abs(face.yaw ?? 0)
                let quality = face.quality ?? 0.5
                let acceptT = model.effectiveAccept
                let doubtT = model.effectiveDoubtUpper

                let poseBlocked = !model.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
                let competingID: String? = (second != nil && marginToSecond < 0.045) ? knownModels[second!.idx].id : nil
                let closeCompetitor = competingID != nil && (marginToSecond < 0.032 || competingDist <= acceptT + 0.025)

                if !poseBlocked && best.dist <= acceptT {
                    claimedFramesByPerson[model.id, default: []].insert(fkey)
                    knownMembers[model.id, default: []].append((face, best.dist))
                    if Self.isReliableBridgeExpansionFace(face, acceptT: acceptT, rejectedFaces: model.rejectedFaces) {
                        nextFrontierByPerson[model.id, default: []].append(face)
                    }
                    continue
                }

                if let promotedDist = Self.canBridgePromote(
                    face: face,
                    candidateDist: best.dist,
                    acceptT: acceptT,
                    doubtUpper: doubtT,
                    hasCompetitor: closeCompetitor,
                    poseBlocked: poseBlocked,
                    rejectedFaces: model.rejectedFaces,
                    frontierAnchors: frontierAnchorsByPerson[model.id] ?? [],
                    allAnchors: allBridgeAnchorsByPerson[model.id] ?? [],
                    corroboratedOnly: corroboratedOnly
                ) {
                    claimedFramesByPerson[model.id, default: []].insert(fkey)
                    knownMembers[model.id, default: []].append((face, promotedDist))
                    if Self.isReliableBridgeExpansionFace(face, acceptT: acceptT, rejectedFaces: model.rejectedFaces) {
                        nextFrontierByPerson[model.id, default: []].append(face)
                    }
                    continue
                }

                nextDeferred.append(entry)
            }

            remainingDeferred = nextDeferred
            if nextFrontierByPerson.isEmpty { break }
            for (pid, added) in nextFrontierByPerson {
                allBridgeAnchorsByPerson[pid, default: []].append(contentsOf: added)
            }
            frontierAnchorsByPerson = nextFrontierByPerson
        }

        for entry in remainingDeferred {
            let face = entry.face
            let fkey = Self.frameKey(for: face)
            let eligibleScores = entry.scores.filter { !(claimedFramesByPerson[knownModels[$0.idx].id]?.contains(fkey) ?? false) }
            guard let best = eligibleScores.first else {
                remainingFaces.append(face)
                continue
            }

            let model = knownModels[best.idx]
            let second = eligibleScores.dropFirst().first
            let marginToSecond = (second?.dist ?? 2.0) - best.dist
            let yaw = abs(face.yaw ?? 0)
            let quality = face.quality ?? 0.5
            let minPx = face.minFacePixels ?? 40
            let acceptT = model.effectiveAccept
            let doubtT = model.effectiveDoubtUpper

            let poseBlocked = !model.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
            let competingID: String? = (second != nil && marginToSecond < 0.045) ? knownModels[second!.idx].id : nil

            if !poseBlocked && best.dist <= acceptT {
                claimedFramesByPerson[model.id, default: []].insert(fkey)
                knownMembers[model.id, default: []].append((face, best.dist))
                continue
            }

            remainingFaces.append(face)
            if best.dist <= doubtT && !model.skippedSet.contains(face.id) {
                let reason = Self.doubtReason(distance: best.dist, threshold: acceptT,
                                              yaw: yaw, quality: quality, minPx: minPx,
                                              competingName: competingID.flatMap { data.names[$0] },
                                              inGroup: false)
                knownDoubts[model.id, default: []].append(DoubtMatch(
                    faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                    frameTime: face.frameTime,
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
                        frameTime: face.frameTime,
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
            var subCentroids: [[Float]]
            var minProtoDot: Float
            var maxProtoSin: Float
        }

        var clusters: [UnknownCluster] = []
        let coreAccept: Float = 0.455
        let defaultAccept: Float = 0.500
        let defaultDoubtUpper: Float = 0.560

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
                if quality >= 0.14 && yaw < 0.68 && minPx >= 26 && clusters[bestIdx].prototypes.count < 14,
                   let fv = face.featureVec {
                    let minProtoDist = Self.nearestPrototypeDistance(to: face, in: clusters[bestIdx].prototypes)
                    if clusters[bestIdx].prototypes.count < 4 || minProtoDist >= 0.11 {
                        clusters[bestIdx].prototypes.append(face)
                        let p = clusters[bestIdx].prototypes
                        let w = p.map { max(0.3, $0.quality ?? 0.4) }
                        if let cf = Self.weightedCentroid(faces: p, weights: w) {
                            clusters[bestIdx].centroidF = cf
                            (clusters[bestIdx].minProtoDot, clusters[bestIdx].maxProtoSin) = Self.protoAngleBounds(centroid: cf, prototypes: p)
                        }
                    }
                    _ = fv
                }
            } else if quality >= 0.12 && minPx >= 26, let fv = face.featureVec {
                clusters.append(UnknownCluster(
                    members: [(face, 0.0)],
                    prototypes: [face],
                    centroidF: fv,
                    subCentroids: [fv],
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
                    guard cd <= 0.545 else { continue }

                    var pairDists: [Float] = []
                    pairDists.reserveCapacity(clusters[i].prototypes.count * clusters[j].prototypes.count)
                    var minProto = Float.greatestFiniteMagnitude
                    var sumProto: Float = 0
                    for pa in clusters[i].prototypes {
                        guard let va = pa.featureVec else { continue }
                        for pb in clusters[j].prototypes {
                            guard let vb = pb.featureVec else { continue }
                            let pd = Self.cosineDistance(va, vb)
                            if pd < minProto { minProto = pd }
                            sumProto += pd
                            pairDists.append(pd)
                        }
                    }
                    guard !pairDists.isEmpty else { continue }
                    let meanProto = sumProto / Float(pairDists.count)

                    let standardMerge = cd <= 0.510 && minProto <= 0.475 && meanProto <= 0.555
                    var bridgeMerge = false
                    if !standardMerge && clusters[i].prototypes.count >= 2 && clusters[j].prototypes.count >= 2 && meanProto <= 0.570 {
                        pairDists.sort()
                        let k = min(3, pairDists.count)
                        let topKMean = pairDists.prefix(k).reduce(0, +) / Float(k)
                        bridgeMerge = topKMean <= 0.470
                    }
                    guard standardMerge || bridgeMerge else { continue }

                    let mergeScore = 0.55 * cd + 0.45 * minProto
                    if bestPair == nil || mergeScore < bestPair!.score {
                        bestPair = (i, j, mergeScore)
                    }
                }
            }

            guard let merge = bestPair else { break }
            let keep = clusters[merge.i].members.count >= clusters[merge.j].members.count ? merge.i : merge.j
            let drop = keep == merge.i ? merge.j : merge.i

            clusters[keep].members.append(contentsOf: clusters[drop].members)
            let combinedPool = (clusters[keep].prototypes + clusters[drop].prototypes)
                .sorted { clusterQualityScore($0) > clusterQualityScore($1) }
            clusters[keep].prototypes = Self.selectDiversePrototypes(
                from: combinedPool,
                refSet: [],
                confirmedSet: [],
                limit: 16
            )
            let w = clusters[keep].prototypes.map { max(0.3, $0.quality ?? 0.4) }
            if let cf = Self.weightedCentroid(faces: clusters[keep].prototypes, weights: w) {
                clusters[keep].centroidF = cf
            }
            clusters.remove(at: drop)
        }

        // Drop unmerged unnamed singleton clusters before Stage 2c so isolated outliers can match
        // a real cluster cleanly instead of matching themselves at distance 0.
        clusters.removeAll { c in
            let uniqueItems = Set(c.members.map(\.face.itemID))
            if uniqueItems.count >= 2 { return false }
            return !c.members.contains { data.names[resolveMerge($0.face.id)] != nil }
        }

        for i in clusters.indices {
            let subs = Self.buildSubCentroids(from: clusters[i].prototypes, refSet: [], confirmedSet: [], maxModes: 4)
            clusters[i].subCentroids = subs
            (clusters[i].minProtoDot, clusters[i].maxProtoSin) = Self.protoAngleBounds(
                centroid: clusters[i].centroidF,
                prototypes: clusters[i].prototypes,
                subCentroids: subs
            )
            clusters[i].members.removeAll()
        }

        // Stage 2c: Reassign all remaining unknown faces cleanly against the merged multi-mode cluster centroids.
        var unknownDoubtsByCluster: [Int: [DoubtMatch]] = [:]
        var unknownCandidates: [(face: FaceRecord, matches: [(ci: Int, dist: Float)])] = []
        unknownCandidates.reserveCapacity(sortedUnknown.count)

        for face in sortedUnknown {
            var matches: [(ci: Int, dist: Float)] = []
            for (ci, c) in clusters.enumerated() {
                guard let d = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: c.centroidF,
                    subCentroids: c.subCentroids,
                    prototypes: c.prototypes,
                    referenceIDs: [],
                    minProtoDot: c.minProtoDot,
                    maxProtoSin: c.maxProtoSin,
                    maxRelevantDist: defaultDoubtUpper
                ) else { continue }
                matches.append((ci, d))
            }
            if !matches.isEmpty {
                matches.sort { $0.dist < $1.dist }
                unknownCandidates.append((face, matches))
            }
        }
        unknownCandidates.sort {
            if $0.matches[0].dist != $1.matches[0].dist { return $0.matches[0].dist < $1.matches[0].dist }
            return $0.face.id < $1.face.id
        }

        var claimedClusterFrames: [Int: Set<String>] = [:]
        for entry in unknownCandidates {
            let face = entry.face
            let quality = face.quality ?? 0.4
            let yaw = abs(face.yaw ?? 0)
            let minPx = face.minFacePixels ?? 40
            let fkey = Self.frameKey(for: face)

            guard let chosen = entry.matches.first(where: { !(claimedClusterFrames[$0.ci]?.contains(fkey) ?? false) }) else {
                continue
            }
            let bestIdx = chosen.ci
            let bestDist = chosen.dist

            if bestDist <= defaultAccept {
                claimedClusterFrames[bestIdx, default: []].insert(fkey)
                clusters[bestIdx].members.append((face, bestDist))
                let nearestProto = Self.nearestPrototypeDistance(to: face, in: clusters[bestIdx].prototypes)
                let borderline = Self.isBorderlineMatch(
                    distance: bestDist,
                    acceptT: defaultAccept,
                    nearestProtoDist: nearestProto,
                    competingID: nil,
                    minRejDist: Float.greatestFiniteMagnitude,
                    quality: quality,
                    minPx: minPx
                )
                if borderline {
                    unknownDoubtsByCluster[bestIdx, default: []].append(DoubtMatch(
                        faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                        frameTime: face.frameTime,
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
                    frameTime: face.frameTime,
                    distance: bestDist,
                    confidence: Self.confidencePercent(distance: bestDist, threshold: defaultAccept),
                    reason: Self.doubtReason(distance: bestDist, threshold: defaultAccept,
                                             yaw: yaw, quality: quality, minPx: minPx,
                                             competingName: nil, inGroup: false),
                    isCurrentlyInGroup: false, competingPersonID: nil
                ))
            }
        }

        // Safely absorb cohesive unnamed sub-clusters whose prototypes clearly belong to a single known person
        // with no close competing person or rejected lookalike conflict.
        if !knownModels.isEmpty && !clusters.isEmpty {
            for ci in clusters.indices {
                let cluster = clusters[ci]
                guard cluster.members.count >= 2,
                      !cluster.prototypes.isEmpty,
                      !cluster.members.contains(where: { data.names[resolveMerge($0.face.id)] != nil }) else {
                    continue
                }
                let hiddenMatched = cluster.members.contains { hiddenSet.contains(resolveMerge($0.face.id)) }
                if hiddenMatched { continue }

                var modelScores: [(idx: Int, top2Mean: Float, bestProto: Float, closeCount: Int)] = []
                for (mi, model) in knownModels.enumerated() {
                    if cluster.members.contains(where: { model.rejectedSet.contains($0.face.id) }) { continue }
                    let centD = Self.cosineDistance(cluster.centroidF, model.centroidF)
                    guard centD <= 0.62 else { continue }

                    var pDists: [Float] = []
                    pDists.reserveCapacity(cluster.prototypes.count)
                    for p in cluster.prototypes {
                        let rawD = Self.prototypeDistance(
                            face: p,
                            centroidFeature: model.centroidF,
                            subCentroids: model.subCentroids,
                            prototypes: model.anchors,
                            confirmedAnchors: model.confirmedAnchors,
                            referenceIDs: model.refSet,
                            confirmedIDs: model.confirmedSet
                        )
                        let d = Self.applyNegativeRepulsion(
                            baseDistance: rawD,
                            face: p,
                            rejectedFaces: model.rejectedFaces,
                            positiveAnchors: model.positiveAnchors
                        )
                        pDists.append(d)
                    }
                    pDists.sort()
                    guard let bestP = pDists.first else { continue }
                    let k = min(2, pDists.count)
                    let top2Mean = pDists.prefix(k).reduce(0, +) / Float(k)
                    let closeCount = pDists.prefix(while: { $0 <= model.effectiveDoubtUpper }).count
                    modelScores.append((mi, top2Mean, bestP, closeCount))
                }
                guard !modelScores.isEmpty else { continue }
                modelScores.sort { $0.top2Mean < $1.top2Mean }

                let best = modelScores[0]
                let targetModel = knownModels[best.idx]
                let secondTop2 = modelScores.dropFirst().first?.top2Mean ?? 2.0
                let margin = secondTop2 - best.top2Mean

                guard best.top2Mean <= targetModel.effectiveAccept + 0.008,
                      best.bestProto <= targetModel.effectiveAccept - 0.005,
                      best.closeCount >= min(2, cluster.prototypes.count),
                      margin >= 0.065 else {
                    continue
                }

                // Verify rejection safety for every cluster member before absorbing.
                let safeMembers = cluster.members.allSatisfy { entry in
                    guard !targetModel.rejectedFaces.isEmpty else { return true }
                    let minRej = Self.minRejectedDistance(to: entry.face, rejectedFaces: targetModel.rejectedFaces)
                    return minRej >= min(targetModel.effectiveAccept + 0.055, best.top2Mean + 0.085)
                }
                guard safeMembers else { continue }

                var absorbedFaceIDs = Set<String>()
                for entry in cluster.members {
                    let fkey = Self.frameKey(for: entry.face)
                    if claimedFramesByPerson[targetModel.id]?.contains(fkey) == true { continue }
                    if !targetModel.cal.includeSideProfiles && (abs(entry.face.yaw ?? 0) > 0.65 || (entry.face.quality ?? 0.5) < 0.16) {
                        continue
                    }
                    claimedFramesByPerson[targetModel.id, default: []].insert(fkey)
                    knownMembers[targetModel.id, default: []].append((entry.face, min(best.top2Mean, max(entry.dist, targetModel.effectiveAccept - 0.015))))
                    absorbedFaceIDs.insert(entry.face.id)
                }
                if !absorbedFaceIDs.isEmpty {
                    knownDoubts[targetModel.id]?.removeAll { absorbedFaceIDs.contains($0.faceID) }
                    clusters[ci].members.removeAll()
                    unknownDoubtsByCluster[ci] = nil
                }
            }
        }

        if Self.isGlobalAutoRefreshAnchorsEnabled {
            autoRefreshAnchorsIfNeeded(
                from: knownMembers,
                models: &knownModels,
                facesByID: facesByID
            )
        }

        // Build final Person list.
        var result: [Person] = []
        result.reserveCapacity(knownModels.count)
        for model in knownModels {
            result.append(Self.makePerson(
                model: model,
                members: knownMembers[model.id] ?? [],
                doubts: knownDoubts[model.id] ?? [],
                facesByID: facesByID,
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
                    frameTime: entry.face.frameTime,
                    distance: entry.dist,
                    quality: entry.face.quality ?? 0.5,
                    yaw: entry.face.yaw ?? 0,
                    isReference: false,
                    isConfirmed: false
                )
            }.sorted { $0.distance < $1.distance }

            let clusterDoubts = unknownDoubtsByCluster[ci] ?? []
            let inGroupDoubtIDs = Set(clusterDoubts.lazy.filter(\.isCurrentlyInGroup).map(\.faceID))
            let cleanClusterItems = Set(c.members.lazy.filter { !inGroupDoubtIDs.contains($0.face.id) }.map(\.face.itemID))
            let filteredClusterDoubts = clusterDoubts.filter { doubt in
                guard cleanClusterItems.contains(doubt.itemID) else { return true }
                return doubt.isCurrentlyInGroup && doubt.frameTime == nil && doubt.distance <= 0.25
            }.sorted { $0.distance < $1.distance }
            let doubts = Self.deduplicateDoubts(filteredClusterDoubts, facesByID: facesByID)

            let clusterCal = data.calibrations[cid] ?? PersonCalibration()
            let clusterLimits = Self.computeDataLimits(
                anchorFaces: c.members.map(\.face),
                centroid: c.centroidF,
                confirmedCount: clusterCal.confirmedFaceIDs.count,
                rejectedCount: clusterCal.rejectedFaceIDs.count
            )
            let person = Person(
                id: cid,
                name: data.names[cid],
                itemIDs: itemIDs,
                repItemID: rep.itemID,
                repRect: rep.paddedRect,
                repFrameTime: rep.frameTime,
                members: memberModels,
                doubts: doubts,
                calibration: clusterCal,
                dataLimits: clusterLimits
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
        invalidateFaceCaches(keepModels: true)
        scheduleSave()
    }

    func merge(
        _ fromID: String,
        into toID: String,
        sourceSeedFaceIDs: [String] = [],
        targetSeedFaceIDs: [String] = []
    ) {
        ensureLoaded()
        let src = resolveMerge(fromID), dst = resolveMerge(toID)
        guard src != dst else { return }
        if data.names[dst] == nil, let n = data.names[src] { data.names[dst] = n }
        data.names.removeValue(forKey: src)

        var dstCal = data.calibrations[dst] ?? PersonCalibration()
        if dstCal.confirmedFaceIDs.isEmpty {
            let seeds = targetSeedFaceIDs.isEmpty ? [dst] : targetSeedFaceIDs
            for fid in seeds where !dstCal.rejectedFaceIDs.contains(fid) && !dstCal.confirmedFaceIDs.contains(fid) {
                dstCal.confirmedFaceIDs.append(fid)
            }
        }

        let mergeAnchorCap = max(8, dynamicReferenceAnchorLimit(for: dst))
        if let srcCal = data.calibrations[src] {
            for fid in srcCal.confirmedFaceIDs where !dstCal.rejectedFaceIDs.contains(fid) && !dstCal.confirmedFaceIDs.contains(fid) {
                dstCal.confirmedFaceIDs.append(fid)
            }
            for fid in srcCal.referenceFaceIDs where !dstCal.rejectedFaceIDs.contains(fid) && !dstCal.referenceFaceIDs.contains(fid) && dstCal.referenceFaceIDs.count < mergeAnchorCap {
                dstCal.referenceFaceIDs.append(fid)
            }
            for fid in srcCal.rejectedFaceIDs where !dstCal.rejectedFaceIDs.contains(fid) {
                dstCal.rejectedFaceIDs.append(fid)
            }
            for fid in srcCal.skippedFaceIDs where !dstCal.skippedFaceIDs.contains(fid) {
                dstCal.skippedFaceIDs.append(fid)
            }
            if srcCal.confirmedFaceIDs.isEmpty {
                let seeds = sourceSeedFaceIDs.isEmpty ? [src] : sourceSeedFaceIDs
                for fid in seeds where !dstCal.rejectedFaceIDs.contains(fid) && !dstCal.confirmedFaceIDs.contains(fid) {
                    dstCal.confirmedFaceIDs.append(fid)
                }
            }
            dstCal.isCalibrated = dstCal.isCalibrated || srcCal.isCalibrated
            data.calibrations.removeValue(forKey: src)
        } else {
            let seeds = sourceSeedFaceIDs.isEmpty ? [src] : sourceSeedFaceIDs
            for fid in seeds where !dstCal.rejectedFaceIDs.contains(fid) && !dstCal.confirmedFaceIDs.contains(fid) {
                dstCal.confirmedFaceIDs.append(fid)
            }
        }

        if !dstCal.confirmedFaceIDs.isEmpty || !dstCal.referenceFaceIDs.isEmpty || !dstCal.rejectedFaceIDs.isEmpty {
            dstCal.isCalibrated = true
            data.calibrations[dst] = dstCal
        }

        data.merges[src] = dst
        invalidateFaceCaches()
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
        invalidateFaceCaches()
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

    private static var isGlobalAutoRefreshAnchorsEnabled: Bool {
        if let val = UserDefaults.standard.object(forKey: "autoRefreshReferenceAnchors") as? Bool {
            return val
        }
        return true
    }

    private func dynamicReferenceAnchorLimit(for personID: String, existingItemIDs: Set<String>? = nil) -> Int {
        let pid = resolveMerge(personID)
        if let cached = knownModelsCache?.baseModelsByID[pid] {
            return cached.dataLimits.maxReferenceAnchors
        }
        let cal = data.calibrations[pid] ?? PersonCalibration()
        let seedIDs = Set(cal.confirmedFaceIDs).union(cal.referenceFaceIDs).union([pid])
        let faces = data.faces.filter {
            seedIDs.contains($0.id) && (existingItemIDs == nil || existingItemIDs!.contains($0.itemID))
        }
        guard let cent = Self.weightedCentroid(faces: faces, weights: faces.map { _ in Float(1.0) }) else {
            return PersonDataLimits.default.maxReferenceAnchors
        }
        return Self.computeDataLimits(
            anchorFaces: faces,
            centroid: cent,
            confirmedCount: cal.confirmedFaceIDs.count,
            rejectedCount: cal.rejectedFaceIDs.count
        ).maxReferenceAnchors
    }

    /// Promotes a high-quality face into `cal.referenceFaceIDs` up to the person's dynamic capacity.
    /// When `allowSmartUpgradeAtCapacity` is true and capacity is full, it only replaces
    /// the weaker half of the most redundant existing anchor pair if the new face covers a distinct look.
    @discardableResult
    private static func tryPromoteDiverseReferenceAnchor(
        face: FaceRecord,
        into cal: inout PersonCalibration,
        facesByID: [String: FaceRecord],
        maxReferenceAnchors: Int = 8,
        allowSmartUpgradeAtCapacity: Bool
    ) -> Bool {
        let cap = max(4, min(16, maxReferenceAnchors))
        guard !cal.rejectedFaceIDs.contains(face.id),
              !cal.referenceFaceIDs.contains(face.id),
              let fv = face.featureVec,
              (face.quality ?? 0.4) >= 0.16,
              abs(face.yaw ?? 0) < 1.0,
              (face.minFacePixels ?? 40) >= 28 else {
            return false
        }

        if cal.referenceFaceIDs.count < min(4, cap) {
            cal.referenceFaceIDs.append(face.id)
            return true
        }

        let existingRecords: [(idx: Int, face: FaceRecord, fv: [Float])] = cal.referenceFaceIDs.enumerated().compactMap { i, fid in
            guard let f = facesByID[fid], let v = f.featureVec else { return nil }
            return (i, f, v)
        }

        // Replace any stale/missing face ID slot first.
        if let missingIdx = cal.referenceFaceIDs.firstIndex(where: { facesByID[$0]?.featureVec == nil }) {
            cal.referenceFaceIDs[missingIdx] = face.id
            return true
        }

        let minDist = existingRecords.map { cosineDistance(fv, $0.fv) }.min() ?? 1.0
        if cal.referenceFaceIDs.count < cap {
            if minDist >= 0.20 {
                cal.referenceFaceIDs.append(face.id)
                return true
            }
            return false
        }

        guard allowSmartUpgradeAtCapacity,
              !cal.anchorsLocked,
              (face.quality ?? 0.4) >= 0.22,
              abs(face.yaw ?? 0) < 0.85,
              minDist >= 0.25,
              existingRecords.count >= 2 else {
            return false
        }

        // Find the closest redundant pair among existing anchors; only swap if they overlap heavily (< 0.16).
        var bestPairDist: Float = Float.greatestFiniteMagnitude
        var replaceIdx: Int?
        for i in 0..<existingRecords.count {
            for j in (i + 1)..<existingRecords.count {
                let d = cosineDistance(existingRecords[i].fv, existingRecords[j].fv)
                if d < bestPairDist {
                    bestPairDist = d
                    let qi = existingRecords[i].face.quality ?? 0.35
                    let qj = existingRecords[j].face.quality ?? 0.35
                    replaceIdx = qi <= qj ? existingRecords[i].idx : existingRecords[j].idx
                }
            }
        }

        if bestPairDist < 0.16, let idx = replaceIdx {
            cal.referenceFaceIDs[idx] = face.id
            return true
        }
        return false
    }

    private func autoRefreshAnchorsIfNeeded(
        from matchedMembersByPerson: [String: [(face: FaceRecord, dist: Float)]],
        models: inout [KnownModel],
        facesByID: [String: FaceRecord]
    ) {
        var didChangeAny = false
        for i in models.indices {
            let model = models[i]
            guard model.cal.isCalibrated,
                  !model.cal.anchorsLocked,
                  !model.anchors.isEmpty,
                  let members = matchedMembersByPerson[model.id],
                  !members.isEmpty else { continue }

            let strictCutoff = min(model.effectiveAccept - 0.08, 0.40)
            let candidates = members
                .filter { entry in
                    let f = entry.face
                    let q = f.quality ?? 0.4
                    let yaw = abs(f.yaw ?? 0)
                    let minPx = f.minFacePixels ?? 40
                    guard entry.dist <= strictCutoff,
                          q >= 0.28,
                          yaw < 0.70,
                          minPx >= 36,
                          !model.refSet.contains(f.id),
                          !model.rejectedSet.contains(f.id) else { return false }
                    if !model.rejectedFaces.isEmpty {
                        let minRej = Self.minRejectedDistance(to: f, rejectedFaces: model.rejectedFaces)
                        if minRej < 0.48 { return false }
                    }
                    return true
                }
                .sorted { a, b in
                    let da = Self.nearestPrototypeDistance(to: a.face, in: model.anchors, confirmedAnchors: model.confirmedAnchors)
                    let db = Self.nearestPrototypeDistance(to: b.face, in: model.anchors, confirmedAnchors: model.confirmedAnchors)
                    let sa = da + (a.face.quality ?? 0.4) * 0.25
                    let sb = db + (b.face.quality ?? 0.4) * 0.25
                    return sa > sb
                }

            guard let best = candidates.first else { continue }
            var cal = data.calibrations[model.id] ?? model.cal
            if Self.tryPromoteDiverseReferenceAnchor(
                face: best.face,
                into: &cal,
                facesByID: facesByID,
                maxReferenceAnchors: model.dataLimits.maxReferenceAnchors,
                allowSmartUpgradeAtCapacity: true
            ) {
                if !cal.confirmedFaceIDs.contains(best.face.id) {
                    cal.confirmedFaceIDs.append(best.face.id)
                }
                data.calibrations[model.id] = cal
                models[i].cal = cal
                models[i].refSet = Set(cal.referenceFaceIDs)
                models[i].confirmedSet = Set(cal.confirmedFaceIDs)
                didChangeAny = true
            }
        }
        if didChangeAny {
            calibrationPreviewCache = nil
            modelVersionCounter &+= 1
            scheduleSave()
        }
    }

    func confirmFace(_ faceID: String, for personID: String) {
        confirmFaces([faceID], for: personID)
    }

    func confirmFaces(_ faceIDs: [String], for personID: String) {
        guard !faceIDs.isEmpty else { return }
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        let addSet = Set(faceIDs)
        cal.rejectedFaceIDs.removeAll { addSet.contains($0) }
        cal.skippedFaceIDs.removeAll { addSet.contains($0) }

        var existingConfirmed = Set(cal.confirmedFaceIDs)
        for faceID in faceIDs where existingConfirmed.insert(faceID).inserted {
            cal.confirmedFaceIDs.append(faceID)
        }

        let maxRefCap = dynamicReferenceAnchorLimit(for: pid)
        let allowUpgrade = Self.isGlobalAutoRefreshAnchorsEnabled
        var facesByID: [String: FaceRecord]? = nil
        func ensureFaceLookup() -> [String: FaceRecord] {
            if let cached = facesByID { return cached }
            var map: [String: FaceRecord] = [:]
            let wanted = Set(cal.referenceFaceIDs).union(addSet)
            for f in data.faces where wanted.contains(f.id) {
                map[f.id] = f
            }
            facesByID = map
            return map
        }

        for faceID in faceIDs where !cal.referenceFaceIDs.contains(faceID) {
            let map = ensureFaceLookup()
            if let face = map[faceID] {
                _ = Self.tryPromoteDiverseReferenceAnchor(
                    face: face,
                    into: &cal,
                    facesByID: map,
                    maxReferenceAnchors: maxRefCap,
                    allowSmartUpgradeAtCapacity: allowUpgrade
                )
            }
        }

        for otherID in data.calibrations.keys where otherID != pid {
            data.calibrations[otherID]?.confirmedFaceIDs.removeAll { addSet.contains($0) }
            data.calibrations[otherID]?.referenceFaceIDs.removeAll { addSet.contains($0) }
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        invalidateFaceCaches(keepModels: true)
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
        invalidateFaceCaches(keepModels: true)
        scheduleSave()
    }

    func skipDoubt(_ faceID: String, for personID: String) {
        skipDoubts([faceID], for: personID)
    }

    func skipDoubts(_ faceIDs: [String], for personID: String) {
        guard !faceIDs.isEmpty else { return }
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        var existingSkipped = Set(cal.skippedFaceIDs)
        for faceID in faceIDs where existingSkipped.insert(faceID).inserted {
            cal.skippedFaceIDs.append(faceID)
        }
        data.calibrations[pid] = cal
        invalidateFaceCaches(keepModels: true)
        scheduleSave()
    }

    func toggleReferenceFace(_ faceID: String, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        let maxRefs = dynamicReferenceAnchorLimit(for: pid)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        if let idx = cal.referenceFaceIDs.firstIndex(of: faceID) {
            cal.referenceFaceIDs.remove(at: idx)
        } else {
            cal.rejectedFaceIDs.removeAll { $0 == faceID }
            if !cal.confirmedFaceIDs.contains(faceID) {
                cal.confirmedFaceIDs.append(faceID)
            }
            while cal.referenceFaceIDs.count >= maxRefs {
                cal.referenceFaceIDs.removeFirst()
            }
            cal.referenceFaceIDs.append(faceID)
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        invalidateFaceCaches(keepModels: true)
        scheduleSave()
    }

    func addReferenceFace(_ faceID: String, to personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        let maxRefs = dynamicReferenceAnchorLimit(for: pid)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        cal.rejectedFaceIDs.removeAll { $0 == faceID }
        cal.skippedFaceIDs.removeAll { $0 == faceID }
        if !cal.confirmedFaceIDs.contains(faceID) { cal.confirmedFaceIDs.append(faceID) }
        if !cal.referenceFaceIDs.contains(faceID) {
            while cal.referenceFaceIDs.count >= maxRefs { cal.referenceFaceIDs.removeFirst() }
            cal.referenceFaceIDs.append(faceID)
        }
        for otherID in data.calibrations.keys where otherID != pid {
            data.calibrations[otherID]?.confirmedFaceIDs.removeAll { $0 == faceID }
            data.calibrations[otherID]?.referenceFaceIDs.removeAll { $0 == faceID }
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        invalidateFaceCaches(keepModels: true)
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
        invalidateFaceCaches(keepModels: true)
        scheduleSave()
        return faceID
    }

    func updateCalibration(
        for personID: String,
        sensitivity: Double,
        includeSideProfiles: Bool,
        lockReferenceAnchors: Bool? = nil,
        dynamicThreshold: Bool? = nil,
        markCalibrated: Bool = true
    ) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        cal.sensitivity = min(max(sensitivity, 0), 1)
        cal.includeSideProfiles = includeSideProfiles
        if let lockReferenceAnchors {
            cal.lockReferenceAnchors = lockReferenceAnchors ? true : nil
        }
        if let dynamicThreshold {
            cal.dynamicThreshold = dynamicThreshold ? nil : false
        }
        if markCalibrated { cal.isCalibrated = true }
        data.calibrations[pid] = cal
        calibrationPreviewCache = nil
        modelVersionCounter &+= 1
        scheduleSave()
    }

    func setDynamicThreshold(_ enabled: Bool, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        cal.dynamicThreshold = enabled ? nil : false
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        calibrationPreviewCache = nil
        modelVersionCounter &+= 1
        scheduleSave()
    }

    func setAnchorsLocked(_ locked: Bool, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        cal.lockReferenceAnchors = locked ? true : nil
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        calibrationPreviewCache = nil
        modelVersionCounter &+= 1
        scheduleSave()
    }

    func autoPickReferenceAnchorsAndRecalibrate(
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        ensureLoaded()
        let pid = resolveMerge(personID)
        let currentPerson = recalibratePerson(pid, existingItemIDs: existingItemIDs)
            ?? people(existingItemIDs: existingItemIDs).first(where: { $0.id == pid })
        guard let currentPerson, !currentPerson.members.isEmpty else { return currentPerson }

        var cal = data.calibrations[pid] ?? currentPerson.calibration
        let rejected = Set(cal.rejectedFaceIDs)
        let facesByID = Dictionary(
            data.faces.filter { existingItemIDs.contains($0.itemID) }.map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )

        let cleanPool = currentPerson.members.compactMap { member -> FaceRecord? in
            guard !rejected.contains(member.faceID),
                  let f = facesByID[member.faceID],
                  f.featureVec != nil else { return nil }
            let q = f.quality ?? 0.4
            let yaw = abs(f.yaw ?? 0)
            let minPx = f.minFacePixels ?? 40
            guard q >= 0.16 && yaw < 0.85 && minPx >= 28 else { return nil }
            return member.isConfirmed || member.distance <= 0.44 ? f : nil
        }

        let fallbackPool = currentPerson.members.compactMap { member -> FaceRecord? in
            guard !rejected.contains(member.faceID),
                  let f = facesByID[member.faceID],
                  f.featureVec != nil else { return nil }
            return f
        }

        let pool = cleanPool.count >= 4 ? cleanPool : fallbackPool
        guard !pool.isEmpty else { return currentPerson }

        let confirmedSet = Set(cal.confirmedFaceIDs)
        let targetMaxRefs = currentPerson.dataLimits.maxReferenceAnchors
        let picked = Self.selectDiversePrototypes(
            from: pool,
            refSet: [],
            confirmedSet: confirmedSet,
            limit: targetMaxRefs
        )
        guard !picked.isEmpty else { return currentPerson }

        cal.referenceFaceIDs = picked.map(\.id)
        for f in picked where !cal.confirmedFaceIDs.contains(f.id) {
            cal.confirmedFaceIDs.append(f.id)
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        invalidateFaceCaches(keepModels: true)
        scheduleSave()
        return recalibratePerson(pid, existingItemIDs: existingItemIDs)
    }

    func resetCalibration(for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        data.calibrations[pid] = nil
        invalidateFaceCaches()
        scheduleSave()
    }

    private func buildPreviewCache(pid: String, existingItemIDs: Set<String>) -> CalibrationPreviewCache? {
        guard let space = prepareFaceSpace(existingItemIDs: existingItemIDs) else { return nil }
        var (knownModels, baseModelsByID, claimedByKnown) = buildKnownModels(from: space, cacheResult: true)
        guard let targetIdx = knownModels.firstIndex(where: { $0.id == pid }),
              let targetBase = baseModelsByID[pid] else { return nil }
        let targetModel = knownModels[targetIdx]

        var confirmedItemIDs = Set<String>()
        var claimedFrames = Set<String>()
        for model in knownModels {
            if model.id == targetModel.id {
                for fid in model.confirmedSet {
                    if let f = space.facesByID[fid] {
                        confirmedItemIDs.insert(f.itemID)
                        claimedFrames.insert(Self.frameKey(for: f))
                    }
                }
                if model.confirmedSet.isEmpty,
                   let root = space.facesByID[model.id],
                   !model.rejectedSet.contains(model.id) {
                    claimedByKnown.insert(root.id)
                    confirmedItemIDs.insert(root.itemID)
                    claimedFrames.insert(Self.frameKey(for: root))
                }
            } else if model.confirmedSet.isEmpty,
                      let root = space.facesByID[model.id],
                      !model.rejectedSet.contains(model.id) {
                claimedByKnown.insert(root.id)
            }
        }

        // Upper bound covering sensitivity 1.0 + max calibration expansion + doubt window.
        let maxCutoff: Float = 0.72
        var candidates: [PreviewCandidate] = []
        candidates.reserveCapacity(128)

        for face in space.faces where !claimedByKnown.contains(face.id) {
            guard !targetModel.rejectedSet.contains(face.id) else { continue }
            guard let rawDist = Self.fastPrototypeDistance(
                face: face,
                centroidFeature: targetModel.centroidF,
                subCentroids: targetModel.subCentroids,
                prototypes: targetModel.anchors,
                confirmedAnchors: targetModel.confirmedAnchors,
                referenceIDs: targetModel.refSet,
                confirmedIDs: targetModel.confirmedSet,
                minProtoDot: targetModel.minProtoDot,
                maxProtoSin: targetModel.maxProtoSin,
                maxRelevantDist: maxCutoff
            ) else { continue }

            let d = Self.applyNegativeRepulsion(
                baseDistance: rawDist,
                face: face,
                rejectedFaces: targetModel.rejectedFaces,
                positiveAnchors: targetModel.positiveAnchors
            )
            guard d <= maxCutoff else { continue }

            let otherCutoff = d + 0.045
            var betterCount = 0
            var bestOther: (idx: Int, dist: Float)?
            var closestAtOrAboveTarget: (idx: Int, dist: Float)?

            for (oi, om) in knownModels.enumerated() where oi != targetIdx {
                guard !om.rejectedSet.contains(face.id) else { continue }
                guard let omRaw = Self.fastPrototypeDistance(
                    face: face,
                    centroidFeature: om.centroidF,
                    subCentroids: om.subCentroids,
                    prototypes: om.anchors,
                    confirmedAnchors: om.confirmedAnchors,
                    referenceIDs: om.refSet,
                    confirmedIDs: om.confirmedSet,
                    minProtoDot: om.minProtoDot,
                    maxProtoSin: om.maxProtoSin,
                    maxRelevantDist: otherCutoff
                ) else { continue }

                let od = Self.applyNegativeRepulsion(
                    baseDistance: omRaw,
                    face: face,
                    rejectedFaces: om.rejectedFaces,
                    positiveAnchors: om.positiveAnchors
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
            var bestOtherAccepted = false
            if let bestOther {
                let m1 = knownModels[bestOther.idx]
                let poseBlocked1 = !m1.cal.includeSideProfiles && (yaw > 0.65 || quality < 0.16)
                bestOtherAccepted = !poseBlocked1 && bestOther.dist <= m1.effectiveAccept
                if bestOtherAccepted { continue }
            }

            let marginToSecond = (closestAtOrAboveTarget?.dist ?? 2.0) - d
            let competingDist = closestAtOrAboveTarget?.dist ?? Float.greatestFiniteMagnitude
            let hasCloseCompetitor = (closestAtOrAboveTarget != nil && marginToSecond < 0.045)
            let nearestProtoDist = Self.nearestPrototypeDistance(
                to: face,
                in: targetModel.anchors,
                confirmedAnchors: targetModel.confirmedAnchors
            )
            let minRejDist = Self.minRejectedDistance(to: face, rejectedFaces: targetModel.rejectedFaces)

            candidates.append(PreviewCandidate(
                face: face,
                faceID: face.id,
                itemID: face.itemID,
                frameKey: Self.frameKey(for: face),
                distance: d,
                nearestProtoDist: nearestProtoDist,
                minRejDist: minRejDist,
                yaw: yaw,
                quality: quality,
                minPx: minPx,
                skipped: targetModel.skippedSet.contains(face.id),
                betterCount: betterCount,
                hasCloseCompetitor: hasCloseCompetitor,
                competingMargin: marginToSecond,
                competingDist: competingDist
            ))
        }

        candidates.sort { $0.distance < $1.distance }
        return CalibrationPreviewCache(
            personID: pid,
            existingItemIDs: existingItemIDs,
            rawFaceCount: data.faces.count,
            scannedCount: data.scanned.count,
            stateSignature: "\(modelVersionCounter)|\(pid)",
            baseModel: targetBase,
            confirmedItemIDs: confirmedItemIDs,
            claimedFrames: claimedFrames,
            candidates: candidates
        )
    }

    /// Computes live match & doubt counts for the sensitivity slider without mutating saved state.
    /// Uses a precomputed per-person candidate cache so live dragging evaluates in under a millisecond.
    func previewCalibration(
        personID: String,
        sensitivity: Double,
        includeSideProfiles: Bool,
        dynamicThreshold: Bool = true,
        existingItemIDs: Set<String>
    ) -> (matchedCount: Int, doubtCount: Int, effectiveAccept: Float, adjustment: Float) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        let sig = "\(modelVersionCounter)|\(pid)"

        let cached: CalibrationPreviewCache
        if let existing = calibrationPreviewCache,
           existing.personID == pid,
           existing.stateSignature == sig,
           existing.rawFaceCount == data.faces.count,
           existing.scannedCount == data.scanned.count,
           existing.existingItemIDs == existingItemIDs {
            cached = existing
        } else {
            guard let built = buildPreviewCache(pid: pid, existingItemIDs: existingItemIDs) else {
                return (0, 0, 0.50, 0)
            }
            calibrationPreviewCache = built
            cached = built
        }

        var tempCal = data.calibrations[pid] ?? PersonCalibration()
        tempCal.sensitivity = min(max(sensitivity, 0), 1)
        tempCal.includeSideProfiles = includeSideProfiles
        tempCal.dynamicThreshold = dynamicThreshold ? nil : false
        tempCal.isCalibrated = true
        let finalized = Self.finalizeKnownModel(base: cached.baseModel, cal: tempCal)

        var matchedItems = cached.confirmedItemIDs
        var claimedFrames = cached.claimedFrames
        var cleanMembers: [(face: FaceRecord, dist: Float)] = finalized.confirmedAnchors.map { ($0, 0.16) }
        var cleanMemberItems = cached.confirmedItemIDs
        var deferred: [PreviewCandidate] = []
        var previewDoubts: [DoubtMatch] = []
        var doubtFacesByID: [String: FaceRecord] = [:]

        for cand in cached.candidates {
            if cand.distance > finalized.effectiveDoubtUpper { break }
            if claimedFrames.contains(cand.frameKey) { continue }

            let poseBlocked = !includeSideProfiles && (cand.yaw > 0.65 || cand.quality < 0.16)
            if cand.betterCount == 0 && !poseBlocked && cand.distance <= finalized.effectiveAccept {
                claimedFrames.insert(cand.frameKey)
                matchedItems.insert(cand.itemID)
                cleanMembers.append((cand.face, cand.distance))
                let borderline = Self.isBorderlineMatch(
                    distance: cand.distance,
                    acceptT: finalized.effectiveAccept,
                    nearestProtoDist: cand.nearestProtoDist,
                    competingID: cand.hasCloseCompetitor ? "comp" : nil,
                    competingMargin: cand.competingMargin,
                    competingDist: cand.competingDist,
                    minRejDist: cand.minRejDist,
                    quality: cand.quality,
                    minPx: cand.minPx
                )
                if borderline && !cand.skipped {
                    doubtFacesByID[cand.faceID] = cand.face
                    previewDoubts.append(DoubtMatch(
                        faceID: cand.faceID,
                        itemID: cand.itemID,
                        faceRect: cand.face.paddedRect,
                        frameTime: cand.face.frameTime,
                        distance: cand.distance,
                        confidence: Self.confidencePercent(distance: cand.distance, threshold: finalized.effectiveAccept),
                        reason: "",
                        isCurrentlyInGroup: true,
                        competingPersonID: cand.hasCloseCompetitor ? "comp" : nil
                    ))
                } else {
                    cleanMemberItems.insert(cand.itemID)
                }
            } else {
                deferred.append(cand)
            }
        }

        let initialBridgeAnchors = Self.buildBridgeAnchors(
            confirmedAnchors: finalized.confirmedAnchors,
            cleanMembers: cleanMembers,
            acceptT: finalized.effectiveAccept,
            limit: finalized.dataLimits.maxConfirmedAnchors
        )
        var allBridgeAnchors = initialBridgeAnchors
        var frontierAnchors = initialBridgeAnchors
        var remainingDeferred = deferred

        for hop in 0..<3 {
            guard !frontierAnchors.isEmpty, !remainingDeferred.isEmpty else { break }
            var nextFrontier: [FaceRecord] = []
            var nextDeferred: [PreviewCandidate] = []
            let corroboratedOnly = hop > 0

            for cand in remainingDeferred {
                if claimedFrames.contains(cand.frameKey) { continue }
                if cand.betterCount == 0 {
                    let poseBlocked = !includeSideProfiles && (cand.yaw > 0.65 || cand.quality < 0.16)
                    let closeCompetitor = cand.hasCloseCompetitor
                        && (cand.competingMargin < 0.032 || cand.competingDist <= finalized.effectiveAccept + 0.025)
                    if let _ = Self.canBridgePromote(
                        face: cand.face,
                        candidateDist: cand.distance,
                        acceptT: finalized.effectiveAccept,
                        doubtUpper: finalized.effectiveDoubtUpper,
                        hasCompetitor: closeCompetitor,
                        poseBlocked: poseBlocked,
                        rejectedFaces: finalized.rejectedFaces,
                        frontierAnchors: frontierAnchors,
                        allAnchors: allBridgeAnchors,
                        corroboratedOnly: corroboratedOnly
                    ) {
                        claimedFrames.insert(cand.frameKey)
                        matchedItems.insert(cand.itemID)
                        cleanMemberItems.insert(cand.itemID)
                        if Self.isReliableBridgeExpansionFace(cand.face, acceptT: finalized.effectiveAccept, rejectedFaces: finalized.rejectedFaces) {
                            nextFrontier.append(cand.face)
                        }
                        continue
                    }
                }
                nextDeferred.append(cand)
            }

            remainingDeferred = nextDeferred
            if nextFrontier.isEmpty { break }
            allBridgeAnchors.append(contentsOf: nextFrontier)
            frontierAnchors = nextFrontier
        }

        for cand in remainingDeferred {
            if claimedFrames.contains(cand.frameKey) { continue }
            if !cand.skipped {
                doubtFacesByID[cand.faceID] = cand.face
                previewDoubts.append(DoubtMatch(
                    faceID: cand.faceID,
                    itemID: cand.itemID,
                    faceRect: cand.face.paddedRect,
                    frameTime: cand.face.frameTime,
                    distance: cand.distance,
                    confidence: Self.confidencePercent(distance: cand.distance, threshold: finalized.effectiveAccept),
                    reason: "",
                    isCurrentlyInGroup: false,
                    competingPersonID: cand.hasCloseCompetitor ? "comp" : nil
                ))
            }
        }

        let filtered = previewDoubts.filter { doubt in
            guard cleanMemberItems.contains(doubt.itemID) else { return true }
            return doubt.isCurrentlyInGroup && doubt.frameTime == nil && doubt.distance <= 0.25
        }
        let acceptT = finalized.effectiveAccept
        let prioritized = filtered.sorted { a, b in
            let ua = abs(a.distance - acceptT) - (a.competingPersonID != nil ? 0.025 : 0)
            let ub = abs(b.distance - acceptT) - (b.competingPersonID != nil ? 0.025 : 0)
            if abs(ua - ub) > 1e-4 { return ua < ub }
            return a.distance < b.distance
        }
        let dedupedDoubts = Self.deduplicateDoubts(prioritized, facesByID: doubtFacesByID)
        return (matchedItems.count, dedupedDoubts.count, finalized.effectiveAccept, finalized.thresholdAdjustment)
    }

    func confirmFaceAndRecalibrate(
        _ faceID: String,
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        confirmFacesAndRecalibrate([faceID], for: personID, existingItemIDs: existingItemIDs)
    }

    func confirmFacesAndRecalibrate(
        _ faceIDs: [String],
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        confirmFaces(faceIDs, for: personID)
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func rejectFaceAndRecalibrate(
        _ faceID: String,
        from personID: String,
        confirmingSurvivor survivorID: String? = nil,
        existingItemIDs: Set<String>
    ) -> Person? {
        rejectFacesAndRecalibrate([faceID], from: personID, confirmingSurvivor: survivorID, existingItemIDs: existingItemIDs)
    }

    func rejectFacesAndRecalibrate(
        _ faceIDs: [String],
        from personID: String,
        confirmingSurvivor survivorID: String? = nil,
        existingItemIDs: Set<String>
    ) -> Person? {
        if let survivorID {
            confirmFace(survivorID, for: personID)
        }
        rejectFaces(faceIDs, from: personID)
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
        lockReferenceAnchors: Bool? = nil,
        dynamicThreshold: Bool? = nil,
        markCalibrated: Bool = true,
        existingItemIDs: Set<String>
    ) -> Person? {
        updateCalibration(
            for: personID,
            sensitivity: sensitivity,
            includeSideProfiles: includeSideProfiles,
            lockReferenceAnchors: lockReferenceAnchors,
            dynamicThreshold: dynamicThreshold,
            markCalibrated: markCalibrated
        )
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func setDynamicThresholdAndRecalibrate(
        _ enabled: Bool,
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        setDynamicThreshold(enabled, for: personID)
        return recalibratePerson(personID, existingItemIDs: existingItemIDs)
    }

    func setAnchorsLockedAndRecalibrate(
        _ locked: Bool,
        for personID: String,
        existingItemIDs: Set<String>
    ) -> Person? {
        setAnchorsLocked(locked, for: personID)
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
                    frameTime: face.frameTime,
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
                    frameTime: face.frameTime,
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
    func geocode(
        cells: [(key: String, lat: Double, lon: Double)],
        progress: (@Sendable (Int, Int) async -> Void)? = nil,
        onUpdate: @Sendable () async -> Void
    ) async {
        ensureLoaded()
        let todo = cells.filter { data.cells[$0.key] == nil }
        guard !todo.isEmpty else {
            await onUpdate()
            return
        }

        let total = todo.count
        var done = 0
        await progress?(0, total)

        let geocoder = CLGeocoder()
        var sinceUpdate = 0
        for cell in todo {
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
            done += 1
            sinceUpdate += 1
            await progress?(done, total)
            if sinceUpdate % 8 == 0 { save(); await onUpdate() }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        save()
        await onUpdate()
    }
}
