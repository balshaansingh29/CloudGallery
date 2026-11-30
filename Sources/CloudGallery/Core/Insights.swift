import AppKit
import CoreImage
import CoreLocation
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
    /// L2-normalized FeaturePrint Rev2 float vector (768 dims) from eye-aligned, tight inner-face crop.
    var featureVec: [Float]?
    /// L2-normalized, mean-centered 20-D geometric facial landmark descriptor.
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

    var acceptThreshold: Float {
        Float(0.37 + min(max(sensitivity, 0), 1) * 0.17) // Strict 0.37 ... Balanced 0.446 ... Broad 0.54
    }

    var doubtUpperThreshold: Float {
        acceptThreshold + 0.105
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

struct Person: Identifiable, Hashable, Sendable {
    let id: String
    var name: String?
    var itemIDs: [String]
    var repItemID: String
    var repRect: CGRect                                 // normalized, origin bottom-left
    var members: [PersonFaceMember] = []
    var doubts: [DoubtMatch] = []
    var calibration: PersonCalibration = PersonCalibration()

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

// MARK: - Engine

/// On-device face recognition & calibration (Vision + CoreImage) and place naming (reverse geocoding).
/// Face scanning uses small thumbnails or fast local previews, aligns each face by eye line, strips
/// background/clothing, extracts a Vision FeaturePrint Rev2 + geometric facial landmark vector, and
/// applies prototype-based clustering with per-person calibration and uncertain-match review.
actor InsightsEngine {
    static let shared = InsightsEngine()
    static let currentFaceModelVersion = 2

    private struct LegacyNameSeed: Codable, Sendable {
        var name: String
        var anchorItemID: String
        var anchorX: Double
        var anchorY: Double
        var anchorW: Double
        var anchorH: Double
    }

    private struct Saved: Codable {
        var faceModelVersion: Int?
        var faces: [FaceRecord] = []
        var scanned: [String: String] = [:]        // item ID → version tag when scanned
        var names: [String: String] = [:]          // person ID → name
        var merges: [String: String] = [:]         // person ID → person ID it was merged into
        var calibrations: [String: PersonCalibration] = [:]
        var legacySeeds: [LegacyNameSeed] = []
        var cells: [String: String] = [:]          // place cell → place name ("" = nothing found)
    }

    private var data = Saved()
    private var loaded = false
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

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

    /// Automatically upgrades v1 face records (unaligned, over-padded, old threshold) to v2 once,
    /// preserving all user-assigned names by matching each person's representative face box on re-scan.
    private func migrateIfNeeded() {
        let version = data.faceModelVersion ?? 1
        guard version < Self.currentFaceModelVersion else { return }

        if !data.names.isEmpty {
            let facesByID = Dictionary(data.faces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let facesByItem = Dictionary(grouping: data.faces, by: \.itemID)
            var seeds: [LegacyNameSeed] = data.legacySeeds
            for (pid, name) in data.names {
                let targetID = resolveMerge(pid)
                if let face = facesByID[targetID] ?? facesByID[pid] {
                    seeds.append(LegacyNameSeed(
                        name: name,
                        anchorItemID: face.itemID,
                        anchorX: face.x, anchorY: face.y, anchorW: face.w, anchorH: face.h
                    ))
                } else if let anyFace = facesByItem.values.flatMap({ $0 }).first(where: { resolveMerge($0.id) == targetID }) {
                    seeds.append(LegacyNameSeed(
                        name: name,
                        anchorItemID: anyFace.itemID,
                        anchorX: anyFace.x, anchorY: anyFace.y, anchorW: anyFace.w, anchorH: anyFace.h
                    ))
                }
            }
            data.legacySeeds = seeds
        }

        data.faces = []
        data.scanned = [:]
        data.names = [:]
        data.merges = [:]
        data.calibrations = [:]
        data.faceModelVersion = Self.currentFaceModelVersion
        save()
    }

    private func save() {
        data.faceModelVersion = Self.currentFaceModelVersion
        if let raw = try? JSONEncoder().encode(data) {
            try? raw.write(to: fileURL, options: .atomic)
        }
    }

    func reset() {
        data = Saved(faceModelVersion: Self.currentFaceModelVersion)
        loaded = true
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Clears face detections so every photo is re-scanned with the latest model while preserving saved names.
    func prepareRescanPreservingNames() {
        ensureLoaded()
        let facesByID = Dictionary(data.faces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seeds = data.legacySeeds
        for (pid, name) in data.names {
            let target = resolveMerge(pid)
            if let f = facesByID[target] ?? facesByID[pid] {
                seeds.append(LegacyNameSeed(
                    name: name,
                    anchorItemID: f.itemID,
                    anchorX: f.x, anchorY: f.y, anchorW: f.w, anchorH: f.h
                ))
            }
        }
        data.legacySeeds = seeds
        data.faces = []
        data.scanned = [:]
        data.names = [:]
        data.merges = [:]
        data.calibrations = [:]
        save()
    }

    // MARK: - Face Scanning (Eye-Aligned + Tight Crop + Landmarks + Quality)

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
                let newFaces = detect(in: cg, itemID: item.id)
                data.faces.append(contentsOf: newFaces)
                applyLegacySeeds(forItemID: item.id, newFaces: newFaces)
                data.scanned[item.id] = item.versionTag ?? ""
            }
            done += 1
            if done % 20 == 0 || done == todo.count {
                await progress(done, todo.count)
                save()
            }
        }
        save()
    }

    private func applyLegacySeeds(forItemID itemID: String, newFaces: [FaceRecord]) {
        let matchingIndices = data.legacySeeds.indices.filter { data.legacySeeds[$0].anchorItemID == itemID }
        guard !matchingIndices.isEmpty else { return }

        if !newFaces.isEmpty {
            for idx in matchingIndices.reversed() {
                let seed = data.legacySeeds[idx]
                let seedRect = CGRect(x: seed.anchorX, y: seed.anchorY, width: seed.anchorW, height: seed.anchorH)
                let best = newFaces.max { a, b in
                    Self.rectScore(a.paddedRect, seedRect) < Self.rectScore(b.paddedRect, seedRect)
                }
                if let best, data.names[best.id] == nil {
                    data.names[best.id] = seed.name
                }
                data.legacySeeds.remove(at: idx)
            }
        } else {
            for idx in matchingIndices.reversed() {
                data.legacySeeds.remove(at: idx)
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

    private func detect(in cg: CGImage, itemID: String) -> [FaceRecord] {
        let landmarksReq = VNDetectFaceLandmarksRequest()
        landmarksReq.revision = VNDetectFaceLandmarksRequestRevision3

        let handler = VNImageRequestHandler(cgImage: cg)
        guard (try? handler.perform([landmarksReq])) != nil,
              let faceObs = landmarksReq.results, !faceObs.isEmpty else {
            return []
        }

        // Compute capture quality on the detected faces.
        let qualityReq = VNDetectFaceCaptureQualityRequest()
        qualityReq.inputFaceObservations = faceObs
        try? handler.perform([qualityReq])
        let observations = qualityReq.results ?? faceObs

        let imgW = CGFloat(cg.width), imgH = CGFloat(cg.height)
        let baseCI = CIImage(cgImage: cg)
        var detected: [FaceRecord] = []

        for face in observations {
            let b = face.boundingBox
            let pixelW = b.width * imgW
            let pixelH = b.height * imgH
            let minPx = Float(min(pixelW, pixelH))
            guard minPx >= 28, b.width > 0.03, b.height > 0.03 else { continue }

            let pad: CGFloat = 0.22
            let padded = CGRect(
                x: b.minX - b.width * pad,
                y: b.minY - b.height * pad,
                width: b.width * (1 + 2 * pad),
                height: b.height * (1 + 2 * pad)
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !padded.isNull, padded.width > 0, padded.height > 0 else { continue }

            guard let alignedCrop = makeAlignedFaceCrop(
                baseCI: baseCI,
                imageSize: CGSize(width: imgW, height: imgH),
                face: face
            ) else { continue }

            let featureReq = VNGenerateImageFeaturePrintRequest()
            if #available(macOS 14.0, *) {
                featureReq.revision = VNGenerateImageFeaturePrintRequestRevision2
            }
            featureReq.imageCropAndScaleOption = .scaleFill
            guard (try? VNImageRequestHandler(cgImage: alignedCrop).perform([featureReq])) != nil,
                  let fpObs = featureReq.results?.first,
                  let featureVec = Self.normalizedFeatureVector(from: fpObs)
            else { continue }

            let landmarkVec = Self.extractLandmarkVector(face: face, imageSize: CGSize(width: imgW, height: imgH))
            let quality = face.faceCaptureQuality ?? Self.fallbackQuality(minPx: minPx, yaw: face.yaw?.floatValue ?? 0)
            let yaw = face.yaw?.floatValue ?? 0
            let roll = face.roll?.floatValue ?? 0

            detected.append(FaceRecord(
                id: UUID().uuidString,
                itemID: itemID,
                x: padded.minX, y: padded.minY, w: padded.width, h: padded.height,
                tx: b.minX, ty: b.minY, tw: b.width, th: b.height,
                print: nil,
                featureVec: featureVec,
                landmarkVec: landmarkVec,
                quality: quality,
                yaw: yaw,
                roll: roll,
                minFacePixels: minPx
            ))
        }
        return detected
    }

    /// Rotates the image around the face center so the eye line is horizontal, crops tightly to the
    /// inner face (forehead/brows through chin, cheek to cheek — excluding background and clothes),
    /// applies gentle shadow/highlight balancing, and renders to 224x224.
    private func makeAlignedFaceCrop(baseCI: CIImage, imageSize: CGSize, face: VNFaceObservation) -> CGImage? {
        let w = imageSize.width, h = imageSize.height
        let b = face.boundingBox
        let boxCenter = CGPoint(x: b.midX * w, y: b.midY * h)

        var pivot = boxCenter
        var angle: CGFloat = CGFloat(face.roll?.doubleValue ?? 0)
        var cropRect: CGRect

        if let lm = face.landmarks,
           let rightEyeCenter = Self.eyeCenter(pupil: lm.rightPupil, eye: lm.rightEye, imageSize: imageSize),
           let leftEyeCenter = Self.eyeCenter(pupil: lm.leftPupil, eye: lm.leftEye, imageSize: imageSize) {
            let dx = leftEyeCenter.x - rightEyeCenter.x
            let dy = leftEyeCenter.y - rightEyeCenter.y
            let iod = hypot(dx, dy)
            if iod > 8 {
                pivot = CGPoint(x: (leftEyeCenter.x + rightEyeCenter.x) * 0.5,
                                y: (leftEyeCenter.y + rightEyeCenter.y) * 0.5)
                angle = atan2(dy, dx)
                // Inner face centered horizontally on eyes: brow-to-chin & cheek-to-cheek.
                cropRect = CGRect(
                    x: pivot.x - 1.15 * iod,
                    y: pivot.y - 1.45 * iod,
                    width: 2.30 * iod,
                    height: 2.25 * iod
                )
            } else {
                cropRect = CGRect(
                    x: (b.minX + b.width * 0.06) * w,
                    y: (b.minY + b.height * 0.04) * h,
                    width: b.width * 0.88 * w,
                    height: b.height * 0.90 * h
                )
            }
        } else {
            cropRect = CGRect(
                x: (b.minX + b.width * 0.06) * w,
                y: (b.minY + b.height * 0.04) * h,
                width: b.width * 0.88 * w,
                height: b.height * 0.90 * h
            )
        }

        guard cropRect.width >= 12, cropRect.height >= 12 else { return nil }

        // Rotate image around pivot by -angle so eye line is horizontal.
        let rotate = CGAffineTransform(translationX: pivot.x, y: pivot.y)
            .rotated(by: -angle)
            .translatedBy(x: -pivot.x, y: -pivot.y)

        let rotated = baseCI.clampedToExtent().transformed(by: rotate)
        var cropped = rotated.cropped(to: cropRect)

        // Translate crop origin to (0, 0) and scale cleanly to 224x224.
        let targetSize: CGFloat = 224
        let toOrigin = CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY)
        let scale = CGAffineTransform(scaleX: targetSize / cropRect.width, y: targetSize / cropRect.height)
        cropped = cropped.transformed(by: toOrigin.concatenating(scale))

        // Gentle shadow/highlight balancing so dark indoor & bright outdoor photos match cleanly.
        if let balanced = CIFilter(name: "CIHighlightShadowAdjust") {
            balanced.setValue(cropped, forKey: kCIInputImageKey)
            balanced.setValue(0.22, forKey: "inputShadowAmount")
            balanced.setValue(0.92, forKey: "inputHighlightAmount")
            if let out = balanced.outputImage { cropped = out }
        }

        let targetRect = CGRect(x: 0, y: 0, width: targetSize, height: targetSize)
        return ciContext.createCGImage(cropped.cropped(to: targetRect), from: targetRect)
    }

    private static func eyeCenter(
        pupil: VNFaceLandmarkRegion2D?,
        eye: VNFaceLandmarkRegion2D?,
        imageSize: CGSize
    ) -> CGPoint? {
        let region = (pupil?.pointCount ?? 0) > 0 ? pupil : eye
        guard let region, region.pointCount > 0 else { return nil }
        let pts = region.pointsInImage(imageSize: imageSize)
        var sx: CGFloat = 0, sy: CGFloat = 0
        for i in 0..<region.pointCount {
            sx += pts[i].x
            sy += pts[i].y
        }
        return CGPoint(x: sx / CGFloat(region.pointCount), y: sy / CGFloat(region.pointCount))
    }

    private static func normalizedFeatureVector(from obs: VNFeaturePrintObservation) -> [Float]? {
        guard obs.elementType == .float else { return nil }
        let floats = obs.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard !floats.isEmpty else { return nil }
        return l2Normalize(floats)
    }

    private static func fallbackQuality(minPx: Float, yaw: Float) -> Float {
        let sizeScore = min(1.0, max(0.15, (minPx - 24) / 110))
        let poseScore = max(0.2, 1.0 - abs(yaw) / 1.4)
        return sizeScore * poseScore
    }

    /// Extracts a 20-D mean-centered, L2-normalized facial proportion vector invariant to
    /// scale, position, and head roll.
    private static func extractLandmarkVector(face: VNFaceObservation, imageSize: CGSize) -> [Float]? {
        guard let lm = face.landmarks,
              let rEye = eyeCenter(pupil: lm.rightPupil, eye: lm.rightEye, imageSize: imageSize),
              let lEye = eyeCenter(pupil: lm.leftPupil, eye: lm.leftEye, imageSize: imageSize)
        else { return nil }

        let dx = lEye.x - rEye.x
        let dy = lEye.y - rEye.y
        let iod = hypot(dx, dy)
        guard iod > 10 else { return nil }

        let mid = CGPoint(x: (lEye.x + rEye.x) * 0.5, y: (lEye.y + rEye.y) * 0.5)
        let angle = atan2(dy, dx)
        let align = CGAffineTransform(translationX: mid.x, y: mid.y)
            .rotated(by: -angle)
            .translatedBy(x: -mid.x, y: -mid.y)

        func normPoints(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            guard let region, region.pointCount > 0 else { return [] }
            let raw = region.pointsInImage(imageSize: imageSize)
            return (0..<region.pointCount).map { i in
                let p = raw[i].applying(align)
                return CGPoint(x: (p.x - mid.x) / iod, y: (p.y - mid.y) / iod)
            }
        }

        func span(_ pts: [CGPoint]) -> (w: Float, h: Float, cx: Float, cy: Float, minY: Float, maxY: Float)? {
            guard !pts.isEmpty else { return nil }
            var minX = CGFloat.greatestFiniteMagnitude, maxX = -CGFloat.greatestFiniteMagnitude
            var minY = CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
            var sx: CGFloat = 0, sy: CGFloat = 0
            for p in pts {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
                sx += p.x; sy += p.y
            }
            let c = CGFloat(pts.count)
            return (Float(maxX - minX), Float(maxY - minY), Float(sx / c), Float(sy / c), Float(minY), Float(maxY))
        }

        let rEyePts = normPoints(lm.rightEye)
        let lEyePts = normPoints(lm.leftEye)
        let rBrowPts = normPoints(lm.rightEyebrow)
        let lBrowPts = normPoints(lm.leftEyebrow)
        let nosePts = normPoints(lm.nose)
        let crestPts = normPoints(lm.noseCrest)
        let mouthPts = normPoints(lm.outerLips)
        let contourPts = normPoints(lm.faceContour)

        let rEyeS = span(rEyePts), lEyeS = span(lEyePts)
        let rBrowS = span(rBrowPts), lBrowS = span(lBrowPts)
        let noseS = span(nosePts), crestS = span(crestPts)
        let mouthS = span(mouthPts), contourS = span(contourPts)

        func widthAtY(_ targetY: Float, tol: Float = 0.28) -> Float? {
            let near = contourPts.filter { abs(Float($0.y) - targetY) <= tol }
            guard let minX = near.map(\.x).min(), let maxX = near.map(\.x).max(), near.count >= 2 else { return nil }
            return Float(maxX - minX)
        }

        // Approximate average human ratios so vector deviations highlight individual facial proportions.
        let mean: [Float] = [
            0.44, 0.44, 0.14, 0.14, // eye widths & heights
            0.25, 0.25, 0.06, 0.06, // brow heights & arches
            0.70, 0.56, 0.62, 1.04, // nose length, width, eye-to-nose, eye-to-mouth
            0.78, 0.26, 0.30, 1.54, // mouth width, height, philtrum gap, eye-to-chin
            2.05, 1.65, 0.95, 1.33  // cheek/jaw/chin widths & face aspect
        ]

        let rBrowArch: Float? = rBrowPts.count >= 3
            ? Float(rBrowPts[rBrowPts.count / 2].y) - Float((rBrowPts.first!.y + rBrowPts.last!.y) * 0.5)
            : nil
        let lBrowArch: Float? = lBrowPts.count >= 3
            ? Float(lBrowPts[lBrowPts.count / 2].y) - Float((lBrowPts.first!.y + lBrowPts.last!.y) * 0.5)
            : nil

        let chinY = contourS.map { abs($0.minY) }
        let cheekW = widthAtY(-0.45) ?? contourS?.w
        let jawW = widthAtY(-0.95)
        let chinW = widthAtY(-1.28)
        let philtrum: Float? = (noseS != nil && mouthS != nil) ? max(0, noseS!.minY - mouthS!.maxY) : nil

        let raw: [Float?] = [
            rEyeS?.w, lEyeS?.w, rEyeS?.h, lEyeS?.h,
            (rBrowS != nil && rEyeS != nil) ? (rBrowS!.cy - rEyeS!.cy) : nil,
            (lBrowS != nil && lEyeS != nil) ? (lBrowS!.cy - lEyeS!.cy) : nil,
            rBrowArch, lBrowArch,
            crestS?.h ?? noseS?.h,
            noseS?.w,
            noseS.map { abs($0.cy) },
            mouthS.map { abs($0.cy) },
            mouthS?.w, mouthS?.h,
            philtrum,
            chinY,
            cheekW, jawW, chinW,
            (cheekW != nil && chinY != nil && chinY! > 0.4) ? (cheekW! / chinY!) : nil
        ]

        var centered = [Float](repeating: 0, count: mean.count)
        var validCount = 0
        for i in 0..<mean.count {
            if let v = raw[i], v.isFinite {
                centered[i] = v - mean[i]
                validCount += 1
            }
        }
        guard validCount >= 10 else { return nil }
        return l2Normalize(centered)
    }

    // MARK: - Distance & Vector Math

    private static func l2Normalize(_ v: [Float]) -> [Float] {
        var sumSq: Float = 0
        for x in v { sumSq += x * x }
        let norm = sqrt(sumSq)
        guard norm > 1e-6 else { return v }
        let inv = 1 / norm
        return v.map { $0 * inv }
    }

    private static func l2Distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 2.0 }
        var dot: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i] }
        return sqrt(max(0, 2 - 2 * dot))
    }

    private static func weightedCentroid(faces: [FaceRecord], weights: [Float]) -> [Float]? {
        guard let firstVec = faces.first(where: { $0.featureVec != nil })?.featureVec else { return nil }
        var acc = [Float](repeating: 0, count: firstVec.count)
        var used = 0
        for (face, w) in zip(faces, weights) {
            guard let v = face.featureVec, v.count == acc.count else { continue }
            for i in 0..<acc.count { acc[i] += v[i] * w }
            used += 1
        }
        guard used > 0 else { return nil }
        return l2Normalize(acc)
    }

    private static func weightedLandmarkCentroid(faces: [FaceRecord], weights: [Float]) -> [Float]? {
        guard let firstVec = faces.first(where: { $0.landmarkVec != nil })?.landmarkVec else { return nil }
        var acc = [Float](repeating: 0, count: firstVec.count)
        var used = 0
        for (face, w) in zip(faces, weights) {
            guard let v = face.landmarkVec, v.count == acc.count, abs(face.yaw ?? 0) < 0.55 else { continue }
            for i in 0..<acc.count { acc[i] += v[i] * w }
            used += 1
        }
        guard used > 0 else { return nil }
        return l2Normalize(acc)
    }

    private static func faceDistance(_ a: FaceRecord, _ b: FaceRecord) -> Float {
        guard let fa = a.featureVec, let fb = b.featureVec else { return 2.0 }
        let fDist = l2Distance(fa, fb)
        let yawA = abs(a.yaw ?? 0), yawB = abs(b.yaw ?? 0)
        if let la = a.landmarkVec, let lb = b.landmarkVec, yawA < 0.52, yawB < 0.52 {
            let lDist = min(1.1, l2Distance(la, lb) * 0.42)
            return 0.72 * fDist + 0.28 * lDist
        }
        // Slight penalty for extreme profile / missing landmark geometry.
        return fDist + (max(yawA, yawB) > 0.65 ? 0.045 : 0.015)
    }

    private static func prototypeDistance(
        face: FaceRecord,
        centroidFeature: [Float],
        centroidLandmark: [Float]?,
        prototypes: [FaceRecord],
        referenceIDs: Set<String>
    ) -> Float {
        guard let fv = face.featureVec else { return 2.0 }
        let centF = l2Distance(fv, centroidFeature)
        let yaw = abs(face.yaw ?? 0)
        let centComp: Float
        if let cl = centroidLandmark, let fl = face.landmarkVec, yaw < 0.52 {
            let centL = min(1.1, l2Distance(fl, cl) * 0.42)
            centComp = 0.72 * centF + 0.28 * centL
        } else {
            centComp = centF + (yaw > 0.65 ? 0.045 : 0.015)
        }

        var bestProto = Float.greatestFiniteMagnitude
        var bestRef = Float.greatestFiniteMagnitude
        for p in prototypes {
            let d = faceDistance(face, p)
            if d < bestProto { bestProto = d }
            if referenceIDs.contains(p.id), d < bestRef { bestRef = d }
        }

        let blended = 0.55 * centComp + 0.45 * bestProto
        if bestRef < Float.greatestFiniteMagnitude {
            return min(blended, bestRef + 0.02)
        }
        return blended
    }

    private static func confidencePercent(distance: Float, threshold: Float) -> Double {
        // Maps distance ~0.20 -> 99%, threshold -> ~72%, threshold+0.12 -> ~42%
        let norm = Double((distance - 0.20) / max(0.15, threshold - 0.20))
        let conf = 0.99 - norm * 0.27
        return min(0.99, max(0.15, conf))
    }

    // MARK: - People Clustering & Doubt Detection

    private func resolveMerge(_ id: String) -> String {
        var cur = id, hops = 0
        while let next = data.merges[cur], hops < 20 { cur = next; hops += 1 }
        return cur
    }

    func people(existingItemIDs: Set<String>) -> [Person] {
        ensureLoaded()
        let faces = data.faces.filter { existingItemIDs.contains($0.itemID) && $0.featureVec != nil }
        guard !faces.isEmpty else { return [] }
        let facesByID = Dictionary(faces.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // Collect known people (explicitly named, calibrated, or have confirmed/reference anchors).
        var knownIDs = Set<String>()
        for id in data.names.keys { knownIDs.insert(resolveMerge(id)) }
        for (id, cal) in data.calibrations where cal.isCalibrated || !cal.referenceFaceIDs.isEmpty || !cal.confirmedFaceIDs.isEmpty {
            knownIDs.insert(resolveMerge(id))
        }

        struct KnownModel {
            let id: String
            var cal: PersonCalibration
            var refSet: Set<String>
            var confirmedSet: Set<String>
            var rejectedSet: Set<String>
            var skippedSet: Set<String>
            var anchors: [FaceRecord]
            var rejectedFaces: [FaceRecord]
            var centroidF: [Float]
            var centroidL: [Float]?
        }

        var knownModels: [KnownModel] = []
        var claimedByKnown = Set<String>()

        for pid in knownIDs.sorted() {
            var cal = data.calibrations[pid] ?? PersonCalibration()
            // Also gather anchors from any merged sources.
            for (src, _) in data.merges where resolveMerge(src) == pid {
                if let sub = data.calibrations[src] {
                    cal.referenceFaceIDs.append(contentsOf: sub.referenceFaceIDs)
                    cal.confirmedFaceIDs.append(contentsOf: sub.confirmedFaceIDs)
                    cal.rejectedFaceIDs.append(contentsOf: sub.rejectedFaceIDs)
                }
            }

            let refSet = Set(cal.referenceFaceIDs.filter { facesByID[$0] != nil })
            let rejectedSet = Set(cal.rejectedFaceIDs)
            var confirmedSet = Set(cal.confirmedFaceIDs.filter { facesByID[$0] != nil }).union(refSet)
            confirmedSet.subtract(rejectedSet)

            // If a named person was migrated or named before confirming faces, seed from their ID face.
            var anchorFaces: [FaceRecord] = confirmedSet.compactMap { facesByID[$0] }
            if anchorFaces.isEmpty, let rootFace = facesByID[pid], !rejectedSet.contains(pid) {
                anchorFaces = [rootFace]
            }
            guard !anchorFaces.isEmpty else { continue }

            // Also include high-confidence natural neighbors of the root face if user hasn't
            // explicitly confirmed multiple faces yet, so rejecting a single outlier never shrinks a group.
            if confirmedSet.count <= 1, let root = anchorFaces.first {
                let extra = faces.filter { f in
                    f.id != root.id && !rejectedSet.contains(f.id)
                    && (f.quality ?? 0.5) >= 0.30 && abs(f.yaw ?? 0) < 0.5
                    && Self.faceDistance(f, root) < 0.39
                }.prefix(4)
                anchorFaces.append(contentsOf: extra)
            }

            let weights: [Float] = anchorFaces.map { refSet.contains($0.id) ? 2.0 : 1.0 }
            guard let centF = Self.weightedCentroid(faces: anchorFaces, weights: weights) else { continue }
            let centL = Self.weightedLandmarkCentroid(faces: anchorFaces, weights: weights)

            let prototypes = Array(anchorFaces.sorted {
                let ra = refSet.contains($0.id), rb = refSet.contains($1.id)
                if ra != rb { return ra }
                return ($0.quality ?? 0) > ($1.quality ?? 0)
            }.prefix(8))

            let rejectedFaces = cal.rejectedFaceIDs.compactMap { facesByID[$0] }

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
                centroidL: centL
            ))
            claimedByKnown.formUnion(confirmedSet)
        }

        // Track assigned members and doubts for known people.
        var knownMembers: [String: [(face: FaceRecord, dist: Float)]] = [:]
        var knownDoubts: [String: [DoubtMatch]] = [:]

        // First add explicitly confirmed / seed faces.
        for model in knownModels {
            for fid in model.confirmedSet {
                if let f = facesByID[fid] {
                    let d = Self.prototypeDistance(face: f, centroidFeature: model.centroidF,
                                                   centroidLandmark: model.centroidL,
                                                   prototypes: model.anchors, referenceIDs: model.refSet)
                    knownMembers[model.id, default: []].append((f, min(d, 0.25)))
                }
            }
            if model.confirmedSet.isEmpty, let root = facesByID[model.id], !model.rejectedSet.contains(model.id) {
                claimedByKnown.insert(root.id)
                knownMembers[model.id, default: []].append((root, 0.20))
            }
        }

        // Match remaining faces against known people first.
        var remainingFaces: [FaceRecord] = []
        for face in faces where !claimedByKnown.contains(face.id) {
            var scores: [(idx: Int, dist: Float)] = []
            for (idx, model) in knownModels.enumerated() {
                guard !model.rejectedSet.contains(face.id) else { continue }
                var d = Self.prototypeDistance(
                    face: face,
                    centroidFeature: model.centroidF,
                    centroidLandmark: model.centroidL,
                    prototypes: model.anchors,
                    referenceIDs: model.refSet
                )
                // Negative exemplar guard: if close to a rejected face for this person, push outward.
                if let minRej = model.rejectedFaces.map({ Self.faceDistance(face, $0) }).min(),
                   minRej < d + 0.02, minRej < 0.44 {
                    d += 0.08
                }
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
            let acceptT = model.cal.acceptThreshold
            let doubtT = model.cal.doubtUpperThreshold

            let poseBlocked = !model.cal.includeSideProfiles && (yaw > 0.62 || quality < 0.20)
            let competingID: String? = (second != nil && marginToSecond < 0.045) ? knownModels[second!.idx].id : nil

            if !poseBlocked && best.dist <= acceptT {
                knownMembers[model.id, default: []].append((face, best.dist))
                // Borderline or ambiguous auto-match? Also invite user confirmation unless skipped!
                let borderline = best.dist > acceptT - 0.032 || competingID != nil || quality < 0.20 || minPx < 32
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
                // Borderline miss -> ask user!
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
                // Also surface to close second candidate if near doubt zone.
                if let second, second.dist <= knownModels[second.idx].cal.doubtUpperThreshold {
                    let m2 = knownModels[second.idx]
                    if !m2.skippedSet.contains(face.id) && best.dist > acceptT {
                        knownDoubts[m2.id, default: []].append(DoubtMatch(
                            faceID: face.id, itemID: face.itemID, faceRect: face.paddedRect,
                            distance: second.dist,
                            confidence: Self.confidencePercent(distance: second.dist, threshold: m2.cal.acceptThreshold),
                            reason: Self.doubtReason(distance: second.dist, threshold: m2.cal.acceptThreshold,
                                                     yaw: yaw, quality: quality, minPx: minPx,
                                                     competingName: data.names[model.id],
                                                     inGroup: false),
                            isCurrentlyInGroup: false, competingPersonID: model.id
                        ))
                    }
                }
            }
        }

        // Quality-first prototype clustering for remaining unknown faces.
        let sortedUnknown = remainingFaces.sorted { a, b in
            let qa = (a.quality ?? 0.4) - abs(a.yaw ?? 0) * 0.35 + min(1.0, (a.minFacePixels ?? 40) / 140) * 0.25
            let qb = (b.quality ?? 0.4) - abs(b.yaw ?? 0) * 0.35 + min(1.0, (b.minFacePixels ?? 40) / 140) * 0.25
            if qa != qb { return qa > qb }
            return a.id < b.id
        }

        struct UnknownCluster {
            var members: [(face: FaceRecord, dist: Float)]
            var prototypes: [FaceRecord]
            var centroidF: [Float]
            var centroidL: [Float]?
        }

        var clusters: [UnknownCluster] = []
        let defaultAccept: Float = 0.445
        let defaultDoubtUpper: Float = 0.525
        var unknownDoubtsByCluster: [Int: [DoubtMatch]] = [:]

        for face in sortedUnknown {
            let quality = face.quality ?? 0.4
            let yaw = abs(face.yaw ?? 0)
            let minPx = face.minFacePixels ?? 40

            var bestIdx = -1
            var bestDist = Float.greatestFiniteMagnitude
            for (ci, c) in clusters.enumerated() {
                let d = Self.prototypeDistance(
                    face: face,
                    centroidFeature: c.centroidF,
                    centroidLandmark: c.centroidL,
                    prototypes: c.prototypes,
                    referenceIDs: []
                )
                if d < bestDist { bestDist = d; bestIdx = ci }
            }

            if bestIdx >= 0 && bestDist <= defaultAccept {
                clusters[bestIdx].members.append((face, bestDist))
                // Only clear frontal faces update prototypes/centroid to prevent cluster drift.
                if quality >= 0.28 && yaw < 0.55 && minPx >= 34 && clusters[bestIdx].prototypes.count < 7 {
                    clusters[bestIdx].prototypes.append(face)
                    let p = clusters[bestIdx].prototypes
                    let w = [Float](repeating: 1.0, count: p.count)
                    if let cf = Self.weightedCentroid(faces: p, weights: w) {
                        clusters[bestIdx].centroidF = cf
                        clusters[bestIdx].centroidL = Self.weightedLandmarkCentroid(faces: p, weights: w)
                    }
                }
                if bestDist > defaultAccept - 0.03 || quality < 0.20 {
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
            } else {
                if bestIdx >= 0 && bestDist <= defaultDoubtUpper {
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
                // Only good-enough detections start a new cluster so blurry specks don't spawn ghost people.
                if quality >= 0.16 && minPx >= 30, let fv = face.featureVec {
                    clusters.append(UnknownCluster(
                        members: [(face, 0.0)],
                        prototypes: [face],
                        centroidF: fv,
                        centroidL: face.landmarkVec
                    ))
                }
            }
        }

        // Build final Person list.
        var result: [Person] = []

        for model in knownModels {
            let rawMembers = knownMembers[model.id] ?? []
            // Deduplicate if the same photo accidentally appears twice under one person, keeping best match.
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

            let doubts = (knownDoubts[model.id] ?? [])
                .sorted { $0.distance < $1.distance }

            result.append(Person(
                id: model.id,
                name: data.names[model.id],
                itemIDs: itemIDs,
                repItemID: rep.itemID,
                repRect: rep.paddedRect,
                members: memberModels,
                doubts: doubts,
                calibration: model.cal
            ))
        }

        let usedByKnown = Set(knownModels.map(\.id))
        var usedIDs = usedByKnown

        for (ci, c) in clusters.enumerated() {
            let rawRoot = resolveMerge(c.members[0].face.id)
            let cid: String
            if usedIDs.contains(rawRoot) {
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

            result.append(Person(
                id: cid,
                name: data.names[cid],
                itemIDs: itemIDs,
                repItemID: rep.itemID,
                repRect: rep.paddedRect,
                members: memberModels,
                doubts: doubts,
                calibration: data.calibrations[cid] ?? PersonCalibration()
            ))
        }

        return result.sorted {
            if $0.itemIDs.count != $1.itemIDs.count { return $0.itemIDs.count > $1.itemIDs.count }
            return $0.id < $1.id
        }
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
        if let competingName {
            return "Also resembles \(competingName)"
        }
        if yaw > 0.60 {
            return inGroup ? "Matched from side angle" : "Possible match (side angle)"
        }
        if minPx < 34 || quality < 0.22 {
            return inGroup ? "Matched at low detail" : "Possible match (low detail)"
        }
        if distance <= threshold {
            return "Borderline confidence"
        }
        return "Needs confirmation"
    }

    // MARK: - People Calibration & Feedback Actions

    func rename(_ id: String, to name: String) {
        ensureLoaded()
        data.names[id] = name
        save()
    }

    func merge(_ id: String, into target: String) {
        ensureLoaded()
        guard id != target else { return }
        data.merges[id] = target
        if data.names[target] == nil, let n = data.names[id] { data.names[target] = n }
        data.names[id] = nil

        var targetCal = data.calibrations[target] ?? PersonCalibration()
        if let srcCal = data.calibrations[id] {
            for f in srcCal.referenceFaceIDs where !targetCal.referenceFaceIDs.contains(f) && targetCal.referenceFaceIDs.count < 8 {
                targetCal.referenceFaceIDs.append(f)
            }
            for f in srcCal.confirmedFaceIDs where !targetCal.confirmedFaceIDs.contains(f) {
                targetCal.confirmedFaceIDs.append(f)
            }
            targetCal.isCalibrated = targetCal.isCalibrated || srcCal.isCalibrated
            data.calibrations[target] = targetCal
            data.calibrations[id] = nil
        }
        save()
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
        // Promote early clear confirmations as reference faces automatically (up to 4).
        if cal.referenceFaceIDs.count < 4, !cal.referenceFaceIDs.contains(faceID),
           let face = data.faces.first(where: { $0.id == faceID }),
           (face.quality ?? 0.5) >= 0.28, abs(face.yaw ?? 0) < 0.55 {
            cal.referenceFaceIDs.append(faceID)
        }
        // Remove conflicting confirmation from any other person.
        for otherID in data.calibrations.keys where otherID != pid {
            data.calibrations[otherID]?.confirmedFaceIDs.removeAll { $0 == faceID }
            data.calibrations[otherID]?.referenceFaceIDs.removeAll { $0 == faceID }
        }
        cal.isCalibrated = true
        data.calibrations[pid] = cal
        save()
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
        save()
    }

    func skipDoubt(_ faceID: String, for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        var cal = data.calibrations[pid] ?? PersonCalibration()
        if !cal.skippedFaceIDs.contains(faceID) {
            cal.skippedFaceIDs.append(faceID)
        }
        data.calibrations[pid] = cal
        save()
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
        save()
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
        save()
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
        save()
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
        save()
    }

    func resetCalibration(for personID: String) {
        ensureLoaded()
        let pid = resolveMerge(personID)
        data.calibrations[pid] = nil
        save()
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
        let savedCal = data.calibrations[pid]
        var tempCal = savedCal ?? PersonCalibration()
        tempCal.sensitivity = sensitivity
        tempCal.includeSideProfiles = includeSideProfiles
        tempCal.isCalibrated = true
        data.calibrations[pid] = tempCal
        let result = people(existingItemIDs: existingItemIDs)
        data.calibrations[pid] = savedCal
        guard let person = result.first(where: { $0.id == pid }) else { return (0, 0) }
        return (person.itemIDs.count, person.doubts.count)
    }

    func allDetectedFaces(existingItemIDs: Set<String>, currentPeople: [Person]) -> [DetectedFaceSummary] {
        ensureLoaded()
        var ownerByFaceID: [String: String] = [:]
        for p in currentPeople {
            for m in p.members { ownerByFaceID[m.faceID] = p.id }
        }
        return data.faces
            .filter { existingItemIDs.contains($0.itemID) && $0.featureVec != nil }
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
