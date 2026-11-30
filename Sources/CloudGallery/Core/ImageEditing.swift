import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers

// MARK: - Edit description

enum FilterPreset: String, CaseIterable, Identifiable, Sendable {
    case none, chrome, fade, instant, mono, noir, process, tonal, transfer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "Original"
        case .chrome: "Chrome"
        case .fade: "Fade"
        case .instant: "Instant"
        case .mono: "Mono"
        case .noir: "Noir"
        case .process: "Process"
        case .tonal: "Tonal"
        case .transfer: "Transfer"
        }
    }

    var coreImageName: String? {
        switch self {
        case .none: nil
        case .chrome: "CIPhotoEffectChrome"
        case .fade: "CIPhotoEffectFade"
        case .instant: "CIPhotoEffectInstant"
        case .mono: "CIPhotoEffectMono"
        case .noir: "CIPhotoEffectNoir"
        case .process: "CIPhotoEffectProcess"
        case .tonal: "CIPhotoEffectTonal"
        case .transfer: "CIPhotoEffectTransfer"
        }
    }
}

enum CropAspect: String, CaseIterable, Identifiable {
    case free, original, square, r4x3, r3x4, r3x2, r2x3, r16x9, r9x16

    var id: String { rawValue }

    var title: String {
        switch self {
        case .free: "Free"
        case .original: "Original"
        case .square: "1:1"
        case .r4x3: "4:3"
        case .r3x4: "3:4"
        case .r3x2: "3:2"
        case .r2x3: "2:3"
        case .r16x9: "16:9"
        case .r9x16: "9:16"
        }
    }

    /// width / height in pixels, or nil for a free-form crop.
    func ratio(original: CGSize) -> CGFloat? {
        switch self {
        case .free: nil
        case .original: original.height > 0 ? original.width / original.height : nil
        case .square: 1
        case .r4x3: 4.0 / 3.0
        case .r3x4: 3.0 / 4.0
        case .r3x2: 3.0 / 2.0
        case .r2x3: 2.0 / 3.0
        case .r16x9: 16.0 / 9.0
        case .r9x16: 9.0 / 16.0
        }
    }
}

/// Everything the user can change about a photo. Applied non-destructively to the original pixels.
struct EditState: Equatable, Sendable {
    static let fullCrop = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Orientation is "rotate clockwise `quarterTurns` × 90°, then optionally mirror left-right".
    /// A vertical flip is expressed as mirror + 180°, which keeps the model to two numbers.
    var quarterTurns = 0
    var flipHorizontal = false
    /// Normalised (0…1), top-left origin, relative to the oriented image.
    var crop = EditState.fullCrop

    var autoEnhance = false
    var exposure = 0.0        // EV, -2…2
    var brightness = 0.0      // -0.5…0.5
    var contrast = 1.0        // 0.5…1.5
    var saturation = 1.0      // 0…2
    var highlights = 0.0      // 0…1  (how much to pull bright areas down)
    var shadows = 0.0         // -1…1 (positive lifts dark areas)
    var warmth = 0.0          // -1…1
    var sharpness = 0.0       // 0…2
    var vignette = 0.0        // 0…1
    var filter: FilterPreset = .none

    var isIdentity: Bool { self == EditState() }
}

// MARK: - Rendering pipeline

enum ImageEditor {
    static let context = CIContext()

    private static func normalized(_ image: CIImage) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    /// Applies the edit. `includeCrop` is false while the crop tool is open so the whole frame is visible.
    static func apply(_ input: CIImage, state s: EditState, includeCrop: Bool) -> CIImage {
        var img = normalized(input)

        // Orientation: rotate clockwise (Core Image's y-axis points up, hence the negative angle), then mirror.
        for _ in 0..<(((s.quarterTurns % 4) + 4) % 4) {
            img = normalized(img.transformed(by: CGAffineTransform(rotationAngle: -.pi / 2)))
        }
        if s.flipHorizontal {
            img = normalized(img.transformed(by: CGAffineTransform(scaleX: -1, y: 1)))
        }

        if includeCrop, s.crop != EditState.fullCrop {
            let e = img.extent
            let rect = CGRect(x: e.minX + s.crop.minX * e.width,
                              y: e.minY + (1 - s.crop.maxY) * e.height,      // flip: crop is top-left based
                              width: s.crop.width * e.width,
                              height: s.crop.height * e.height)
            img = normalized(img.cropped(to: rect))
        }

        let extent = img.extent

        if s.autoEnhance {
            for f in img.autoAdjustmentFilters(options: [CIImageAutoAdjustmentOption.redEye: false]) {
                f.setValue(img, forKey: kCIInputImageKey)
                img = f.outputImage ?? img
            }
        }
        if s.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = img
            f.ev = Float(s.exposure)
            img = f.outputImage ?? img
        }
        if s.brightness != 0 || s.contrast != 1 || s.saturation != 1 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.brightness = Float(s.brightness)
            f.contrast = Float(s.contrast)
            f.saturation = Float(s.saturation)
            img = f.outputImage ?? img
        }
        if s.highlights != 0 || s.shadows != 0 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = img
            f.highlightAmount = Float(1 - s.highlights)
            f.shadowAmount = Float(s.shadows)
            img = f.outputImage ?? img
        }
        if s.warmth != 0 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = img
            f.neutral = CIVector(x: 6500, y: 0)
            f.targetNeutral = CIVector(x: CGFloat(6500 - s.warmth * 2500), y: 0)
            img = f.outputImage ?? img
        }
        if s.sharpness != 0 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = img
            f.sharpness = Float(s.sharpness)
            img = f.outputImage ?? img
        }
        if s.vignette != 0 {
            let f = CIFilter.vignette()
            f.inputImage = img
            f.intensity = Float(s.vignette)
            f.radius = 1.5
            img = f.outputImage ?? img
        }
        if let name = s.filter.coreImageName, let f = CIFilter(name: name) {
            f.setValue(img, forKey: kCIInputImageKey)
            img = f.outputImage ?? img
        }
        return img.cropped(to: extent)
    }

    static func render(_ image: CIImage) -> CGImage? {
        guard !image.extent.isInfinite, !image.extent.isEmpty else { return nil }
        let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space)
    }
}

// MARK: - Saving

enum SaveMode { case copy, replace, export }

enum EditSaver {
    struct Output {
        let type: UTType
        let ext: String
        /// True when the edited file can take the original's place without changing its format.
        let canReplace: Bool
    }

    static func output(for name: String) -> Output {
        let ext = (name as NSString).pathExtension
        switch ext.lowercased() {
        case "jpg", "jpeg": return Output(type: .jpeg, ext: ext, canReplace: true)
        case "png": return Output(type: .png, ext: ext, canReplace: true)
        case "heic", "heif": return Output(type: .heic, ext: ext, canReplace: true)
        case "tif", "tiff": return Output(type: .tiff, ext: ext, canReplace: true)
        default: return Output(type: .jpeg, ext: "jpg", canReplace: false)   // RAW, WebP, GIF… → JPEG copy
        }
    }

    // MARK: Photos

    @MainActor
    static func savePhoto(item: MediaItem, account: Account, state: EditState, mode: SaveMode) async throws {
        let out = output(for: item.name)
        let base = ((item.name as NSString).deletingPathExtension)

        switch mode {
        case .copy:
            let original = try localURL(item, account)
            let data = try await renderEncoded(item: item, account: account, state: state, output: out)
            let dest = uniqueURL(beside: original, suffix: " edited", ext: out.ext)
            try data.write(to: dest, options: .atomic)

        case .replace:
            guard out.canReplace else {
                throw GalleryError.unsupported("This format can't be replaced in place. Use Save as Copy instead.")
            }
            let original = try localURL(item, account)
            let data = try await renderEncoded(item: item, account: account, state: state, output: out)
            try replaceFile(at: original, with: data, ext: out.ext)

        case .export:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = base + " edited." + out.ext
            guard panel.runModal() == .OK, let dest = panel.url else { throw GalleryError.cancelled }
            let data = try await renderEncoded(item: item, account: account, state: state, output: out)
            try data.write(to: dest, options: .atomic)
        }
    }

    /// Renders at full resolution from the original bytes and encodes in the original's format,
    /// keeping EXIF/GPS (so the capture date and place survive) but dropping the old orientation tag.
    private static func renderEncoded(
        item: MediaItem, account: Account, state: EditState, output out: Output
    ) async throws -> Data {
        let original = try await MediaLoader.shared.originalData(for: item, account: account)

        return try await Task.detached(priority: .userInitiated) { () throws -> Data in
            guard let src = CGImageSourceCreateWithData(original as CFData, nil),
                  let ci = CIImage(data: original, options: [.applyOrientationProperty: true]) else {
                throw GalleryError.unsupported("This image format can't be edited.")
            }
            let edited = ImageEditor.apply(ci, state: state, includeCrop: true)
            guard let cg = ImageEditor.render(edited) else {
                throw GalleryError.unsupported("Couldn't render the edited image.")
            }

            var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
            // Pixels are already upright and resized, so drop tags that described the old pixels.
            for key in [kCGImagePropertyOrientation, kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight,
                        kCGImagePropertyProfileName, kCGImagePropertyColorModel, kCGImagePropertyDepth] {
                props[key] = nil
            }
            if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = nil
                props[kCGImagePropertyTIFFDictionary] = tiff
            }
            if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif[kCGImagePropertyExifPixelXDimension] = nil
                exif[kCGImagePropertyExifPixelYDimension] = nil
                props[kCGImagePropertyExifDictionary] = exif
            }
            props[kCGImageDestinationLossyCompressionQuality] = 0.92

            let buffer = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(buffer, out.type.identifier as CFString, 1, nil) else {
                throw GalleryError.unsupported("This device can't write \(out.ext.uppercased()) files.")
            }
            CGImageDestinationAddImage(dest, cg, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw GalleryError.unsupported("Couldn't encode the edited image.")
            }
            return buffer as Data
        }.value
    }

    // MARK: Video trim

    @MainActor
    static func saveTrim(item: MediaItem, account: Account, range: CMTimeRange, mode: SaveMode) async throws {
        let ext = (item.name as NSString).pathExtension.lowercased()
        let base = (item.name as NSString).deletingPathExtension

        switch mode {
        case .copy:
            let original = try localURL(item, account)
            let dest = uniqueURL(beside: original, suffix: " trimmed", ext: ext)
            try await exportTrim(item: item, account: account, range: range, to: dest)

        case .replace:
            let original = try localURL(item, account)
            let temp = original.deletingLastPathComponent()
                .appendingPathComponent(".trim-\(UUID().uuidString)." + ext)
            try await exportTrim(item: item, account: account, range: range, to: temp)
            do {
                try FileManager.default.trashItem(at: original, resultingItemURL: nil)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
            try FileManager.default.moveItem(at: temp, to: original)

        case .export:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = base + " trimmed." + ext
            guard panel.runModal() == .OK, let dest = panel.url else { throw GalleryError.cancelled }
            try await exportTrim(item: item, account: account, range: range, to: dest)
        }
    }

    /// Lossless trim: copies the selected range without re-encoding.
    private static func exportTrim(
        item: MediaItem, account: Account, range: CMTimeRange, to destination: URL
    ) async throws {
        let access = try await MediaLoader.shared.streamingAccess(for: item, account: account)
        let options: [String: Any]? = access.headers.isEmpty
            ? nil : ["AVURLAssetHTTPHeaderFieldsKey": access.headers]
        let asset = AVURLAsset(url: access.url, options: options)

        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw GalleryError.unsupported("This video can't be trimmed.")
        }
        try? FileManager.default.removeItem(at: destination)
        session.outputURL = destination
        switch destination.pathExtension.lowercased() {
        case "mov": session.outputFileType = .mov
        case "m4v": session.outputFileType = .m4v
        default: session.outputFileType = .mp4
        }
        session.timeRange = range

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        guard session.status == .completed else {
            throw session.error ?? GalleryError.unsupported("The trimmed video couldn't be saved.")
        }
    }

    // MARK: File helpers

    /// Only folder-based sources can be written to; API sources are read-only.
    private static func localURL(_ item: MediaItem, _ account: Account) throws -> URL {
        guard account.kind == .local, let root = account.rootPath else {
            throw GalleryError.unsupported("This source is read-only. Use Export… to save a copy elsewhere.")
        }
        return URL(fileURLWithPath: root).appendingPathComponent(item.remoteID)
    }

    /// "IMG_1 edited.jpg", then "IMG_1 edited 2.jpg", … next to the original.
    private static func uniqueURL(beside original: URL, suffix: String, ext: String) -> URL {
        let dir = original.deletingLastPathComponent()
        let base = original.deletingPathExtension().lastPathComponent + suffix
        var candidate = dir.appendingPathComponent(base).appendingPathExtension(ext)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return candidate
    }

    /// Writes the new file first, then moves the old one to the Trash, so a failure never loses the original.
    private static func replaceFile(at original: URL, with data: Data, ext: String) throws {
        let temp = original.deletingLastPathComponent()
            .appendingPathComponent(".edit-\(UUID().uuidString)." + ext)
        try data.write(to: temp, options: .atomic)
        do {
            try FileManager.default.trashItem(at: original, resultingItemURL: nil)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        try FileManager.default.moveItem(at: temp, to: original)
    }
}
