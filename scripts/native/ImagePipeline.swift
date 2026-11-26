import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Vision

struct FlowError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct SceneLabel: Codable {
    let name: String
    let confidence: Float
}

struct Metrics: Codable {
    let p10: Double
    let p50: Double
    let p95: Double
    let darkPixels: Double
    let clippedHighlights: Double
}

struct Template: Codable {
    let id: String
    let terrain: [String]
    let light: [String]
    let targetMedian: Double
    let maxExposureEV: Double
    let maxShadowLift: Double
    let maxHighlightReduction: Double
    let vibrance: Double
    let maxAddedHighlightClipping: Double

    func validated() throws {
        let allowedID = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        guard (1...64).contains(id.count), id.unicodeScalars.allSatisfy({ allowedID.contains($0) }),
              Set(terrain).isSubset(of: ["mountain", "forest", "water", "coast", "landscape"]),
              Set(light).isSubset(of: ["dim", "daylight", "backlit", "sunset"]),
              (0.25...0.65).contains(targetMedian), (0...0.5).contains(maxExposureEV),
              (0...0.25).contains(maxShadowLift), (0...0.35).contains(maxHighlightReduction),
              (-0.12...0.12).contains(vibrance), (0...0.006).contains(maxAddedHighlightClipping)
        else { throw FlowError("Invalid template ID, selectors, or adjustment ranges: \(id)") }
    }
}

struct Parameters: Codable {
    let exposureEV: Double
    let shadowLift: Double
    let highlightReduction: Double
    let vibrance: Double

    func scaled(by value: Double) -> Parameters {
        Parameters(exposureEV: exposureEV * value, shadowLift: shadowLift * value,
                   highlightReduction: highlightReduction * value, vibrance: vibrance * value)
    }

    func validated() throws {
        guard (-0.5...0.5).contains(exposureEV), (0...0.25).contains(shadowLift),
              (0...0.35).contains(highlightReduction), (-0.12...0.12).contains(vibrance)
        else { throw FlowError("Adjustment parameters out of bounds") }
    }
}

struct ImageTraits {
    let hdr: Bool
    let hdrGainMap: Bool
    let raw: Bool
    let headroom: Float
    let gainMap: CIImage?
}

struct Assessment: Codable {
    let decision: String
    let reason: String
    let terrain: String?
    let light: String
    let labels: [SceneLabel]
    let before: Metrics
    let after: Metrics?
    let template: String?
    let parameters: Parameters?
    let preview: String?
    let hdr: Bool
    let hdrGainMap: Bool
    let raw: Bool
}

struct ImagePipeline {
    let linearWorking = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    let context: CIContext
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    init() {
        context = CIContext(options: [
            .workingFormat: CIFormat.RGBAh,
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        ])
    }

    func outputColorSpace(for image: CIImage) -> CGColorSpace {
        if let cs = image.colorSpace {
            if cs.isWideGamutRGB { return displayP3 }
            if let name = cs.name as String?,
               name.contains("P3") || name.contains("2020") || name.contains("AdobeRGB") {
                return displayP3
            }
        }
        return srgb
    }

    func read(_ url: URL, hdr: Bool = false) throws -> CIImage {
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: hdr]),
              image.extent.isFinite, image.extent.width > 0, image.extent.height > 0 else {
            throw FlowError("Could not decode image: \(url.lastPathComponent)")
        }
        return image
    }

    func traits(for url: URL) throws -> ImageTraits {
        let expanded = try read(url, hdr: true)
        let headroom = max(1.0, expanded.contentHeadroom)
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let fileType = source.flatMap { CGImageSourceGetType($0) }.flatMap { UTType($0 as String) }
        let raw = fileType?.conforms(to: .rawImage) == true
        let appleGainMap = source.flatMap {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeHDRGainMap)
        } != nil
        let isoGainMap = source.flatMap {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeISOGainMap)
        } != nil
        let gainMap = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .auxiliaryHDRGainMap: true])
        let isHDR = headroom > 1.02 || appleGainMap || isoGainMap || gainMap != nil
        let usableGainMap = !raw && gainMap != nil && headroom > 1.02
        return ImageTraits(hdr: isHDR, hdrGainMap: usableGainMap, raw: raw, headroom: headroom,
                           gainMap: usableGainMap ? gainMap : nil)
    }

    func traits(for data: Data, orientation: CGImagePropertyOrientation) throws -> (CIImage, ImageTraits) {
        guard let base = CIImage(data: data, options: [.expandToHDR: false]) else {
            throw FlowError("Photo data cannot be decoded")
        }
        let sdr = base.oriented(orientation)
        guard sdr.extent.isFinite, sdr.extent.width > 0, sdr.extent.height > 0 else {
            throw FlowError("Photo data has invalid dimensions")
        }
        let expanded = CIImage(data: data, options: [.expandToHDR: true])
        let headroom = max(1.0, expanded?.contentHeadroom ?? 1.0)
        let source = CGImageSourceCreateWithData(data as CFData, nil)
        let fileType = source.flatMap { CGImageSourceGetType($0) }.flatMap { UTType($0 as String) }
        let raw = fileType?.conforms(to: .rawImage) == true
        let appleGainMap = source.flatMap {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeHDRGainMap)
        } != nil
        let isoGainMap = source.flatMap {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex($0, 0, kCGImageAuxiliaryDataTypeISOGainMap)
        } != nil
        let rawGainMap = CIImage(data: data, options: [.auxiliaryHDRGainMap: true])
        let gainMap = rawGainMap?.oriented(orientation)
        let isHDR = headroom > 1.02 || appleGainMap || isoGainMap || gainMap != nil
        let usableGainMap = !raw && gainMap != nil && headroom > 1.02
        let imageTraits = ImageTraits(hdr: isHDR, hdrGainMap: usableGainMap, raw: raw, headroom: headroom,
                                      gainMap: usableGainMap ? gainMap : nil)
        return (sdr, imageTraits)
    }

    func withHeadroom(_ image: CIImage, _ headroom: Float) -> CIImage {
        if #available(macOS 26.0, *) {
            return image.settingContentHeadroom(headroom)
        }
        return image
    }

    func reconstructHDR(sdrEdited: CIImage, traits: ImageTraits, parameters: Parameters) -> CIImage? {
        guard traits.hdrGainMap, let gainMap = traits.gainMap, traits.headroom > 1.02 else { return nil }
        let targetHeadroom = max(1.0, traits.headroom * Float(1.0 - parameters.highlightReduction * 0.35))
        return withHeadroom(sdrEdited.applyingGainMap(gainMap, headroom: targetHeadroom), targetHeadroom)
    }

    func reduced(_ image: CIImage, longestSide: CGFloat) -> CIImage {
        let extent = image.extent
        let base = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let scale = min(1, longestSide / max(extent.width, extent.height))
        return base.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    func writeJPEG(_ image: CIImage, to url: URL, colorSpace: CGColorSpace? = nil, hdrImage: CIImage? = nil) throws {
        let cs = colorSpace ?? outputColorSpace(for: image)
        var options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92
        ]
        if let hdrImage {
            options[.hdrImage] = hdrImage
        }
        try context.writeJPEGRepresentation(of: image, to: url, colorSpace: cs, options: options)
    }

    func writeHEIC(_ image: CIImage, to url: URL, colorSpace: CGColorSpace? = nil, hdrImage: CIImage? = nil) throws {
        let cs = colorSpace ?? outputColorSpace(for: image)
        var options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92
        ]
        if let hdrImage {
            options[.hdrImage] = hdrImage
        }
        try context.writeHEIFRepresentation(of: image, to: url, format: .RGBA8, colorSpace: cs, options: options)
    }

    func metrics(_ image: CIImage) throws -> Metrics {
        let thumb = reduced(image, longestSide: 224)
        let width = max(1, Int(thumb.extent.width))
        let height = max(1, Int(thumb.extent.height))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            context.render(thumb, toBitmap: buffer.baseAddress!, rowBytes: width * 4,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: srgb)
        }
        var values = [Double]()
        var clipped = 0
        var dark = 0
        for i in stride(from: 0, to: bytes.count, by: 4) where bytes[i + 3] >= 250 {
            let red = Double(bytes[i])
            let green = Double(bytes[i + 1])
            let blue = Double(bytes[i + 2])
            let value = (0.2126 * red + 0.7152 * green + 0.0722 * blue) / 255
            values.append(value)
            if value < 0.02 { dark += 1 }
            if value > 0.98 { clipped += 1 }
        }
        guard !values.isEmpty else { throw FlowError("Image has no opaque pixels for analysis") }
        values.sort()
        return Metrics(p10: values[Int(Double(values.count - 1) * 0.10)],
                       p50: values[Int(Double(values.count - 1) * 0.50)],
                       p95: values[Int(Double(values.count - 1) * 0.95)],
                       darkPixels: Double(dark) / Double(values.count),
                       clippedHighlights: Double(clipped) / Double(values.count))
    }

    func labels(_ image: CIImage) throws -> [SceneLabel] {
        let request = VNClassifyImageRequest()
        try VNImageRequestHandler(ciImage: reduced(image, longestSide: 768)).perform([request])
        return (request.results ?? []).prefix(16).map { SceneLabel(name: $0.identifier, confidence: $0.confidence) }
    }

    func terrain(from labels: [SceneLabel]) -> String? {
        let categories: [(String, Set<String>)] = [
            ("mountain", [
                "mountain", "mountains", "mountain_peak", "mountain_range", "cliff", "canyon", "glacier",
                "snowy_mountain", "hill", "hills", "ridge", "volcano", "alps", "peak", "summit",
                "gorge", "ravine", "plateau", "badlands", "snow", "snowfield",
            ]),
            ("forest", [
                "forest", "woodland", "rainforest", "jungle", "grove", "woods", "trees", "tree",
                "bamboo", "pine", "autumn", "foliage", "park", "garden", "botanical_garden", "orchard", "trail",
            ]),
            ("coast", [
                "beach", "coast", "coastline", "seashore", "ocean", "sea", "seascape", "shore",
                "shoreline", "bay", "harbor", "harbour", "island", "pier", "lighthouse", "wave",
                "waves", "sand_dune", "dune", "marina",
            ]),
            ("water", [
                "lake", "river", "waterfall", "pond", "lakefront", "wetland", "stream", "creek",
                "brook", "canal", "reservoir", "lagoon", "fjord", "marsh", "bridge", "dam",
            ]),
            ("landscape", [
                "landscape", "valley", "grassland", "desert", "field", "hillside", "meadow",
                "countryside", "savanna", "nature", "scenery", "vista", "horizon", "sunset", "sunrise",
                "dusk", "twilight", "skyline", "cityscape", "village", "rural", "farmland", "pasture",
                "terrace", "prairie", "tundra", "flower", "flowers", "blossom", "cherry_blossom",
                "sunflower", "lavender", "rainbow", "night_sky", "starry_sky", "aurora",
                "temple", "pagoda", "castle", "palace", "monument", "landmark", "architecture",
            ]),
        ]
        if let direct = labels.lazy.filter({ $0.confidence >= 0.40 }).compactMap({ label in
            categories.first(where: { $0.1.contains(label.name) })?.0
        }).first {
            return direct
        }
        let excluded: Set<String> = [
            "people", "person", "portrait", "selfie", "face", "crowd",
            "food", "dish", "meal", "drink", "beverage",
            "document", "text", "receipt", "screenshot", "screen",
            "pet", "dog", "cat", "indoor",
        ]
        let hasExcluded = labels.contains { excluded.contains($0.name) && $0.confidence >= 0.50 }
        let hasOutdoor = labels.contains { $0.name == "outdoor" && $0.confidence >= 0.65 }
        let skySignals: Set<String> = ["sky", "blue_sky", "cloudy", "cloud", "sunlight", "sunshine", "natural_light"]
        let hasSky = labels.contains { skySignals.contains($0.name) && $0.confidence >= 0.55 }
        if !hasExcluded && hasOutdoor && hasSky {
            return "landscape"
        }
        return nil
    }

    func light(from labels: [SceneLabel], _ metrics: Metrics) -> String {
        if labels.contains(where: { ["sunset", "sunrise", "dusk", "twilight"].contains($0.name) && $0.confidence >= 0.5 }) {
            return "sunset"
        }
        if metrics.p95 > 0.85 && metrics.p10 < 0.10 { return "backlit" }
        if metrics.p50 < 0.37 || metrics.p95 < 0.65 { return "dim" }
        return "daylight"
    }

    func render(_ image: CIImage, _ params: Parameters) -> CIImage {
        var result = image
        if params.exposureEV != 0 { result = result.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: params.exposureEV]) }
        if params.shadowLift != 0 || params.highlightReduction != 0 {
            result = result.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputShadowAmount": params.shadowLift, "inputHighlightAmount": 1.0 - params.highlightReduction
            ])
        }
        if params.vibrance != 0 { result = result.applyingFilter("CIVibrance", parameters: ["inputAmount": params.vibrance]) }
        return result
    }

    private func linear(_ sRGBValue: Double) -> Double {
        sRGBValue <= 0.04045 ? sRGBValue / 12.92 : pow((sRGBValue + 0.055) / 1.055, 2.4)
    }

    private func tune(_ template: Template, before: Metrics, light: String) -> Parameters {
        let neededEV = log2(linear(template.targetMedian) / max(linear(before.p50), 0.01))
        let room = min(1, max(0, (0.99 - before.p95) / 0.22))
        let cap = template.maxExposureEV * room
        let exposure = min(cap, max(-min(0.15, cap), neededEV))
        let shadows = min(template.maxShadowLift, max(0, 0.20 - before.p10) * 0.7)
        let highlights = min(template.maxHighlightReduction, max(0, before.p95 - 0.79) * 0.9)
        return Parameters(exposureEV: light == "sunset" || light == "backlit" ? max(0, exposure) * 0.5 : exposure,
                          shadowLift: shadows, highlightReduction: highlights, vibrance: template.vibrance)
    }

    func analyze(_ image: CIImage, traits: ImageTraits, templates: [Template],
                 includeBalanced: Bool, forceLandscape: Bool, preview: URL) throws -> Assessment {
        let before = try metrics(image)
        let labels = try labels(image)
        let terrain = terrain(from: labels) ?? (forceLandscape ? "landscape" : nil)
        let lighting = light(from: labels, before)
        func response(_ decision: String, _ reason: String, template: Template? = nil, after: Metrics? = nil,
                      params: Parameters? = nil, file: URL? = nil) -> Assessment {
            Assessment(decision: decision, reason: reason, terrain: terrain, light: lighting, labels: labels,
                       before: before, after: after, template: template?.id, parameters: params, preview: file?.path,
                       hdr: traits.hdr, hdrGainMap: traits.hdrGainMap, raw: traits.raw)
        }
        guard let terrain else { return response("skip", "No confident landscape scene label") }
        let needsReview = lighting == "dim" || lighting == "backlit" || lighting == "sunset"
            || before.darkPixels > 0.045 || (before.p95 < 0.76 && before.p50 < 0.43)
        guard includeBalanced || needsReview else { return response("skip", "Tonal range already looks balanced") }
        let selectors = templates.filter {
            ($0.terrain.isEmpty || $0.terrain.contains(terrain)) && ($0.light.isEmpty || $0.light.contains(lighting))
        }
        let template = selectors.first(where: { !$0.terrain.isEmpty }) ?? selectors.first
        guard let template else { return response("needs-template", "No template matches the scene and lighting") }
        let proposed = tune(template, before: before, light: lighting)
        let targetCS = outputColorSpace(for: image)
        for weight in [1.0, 0.5, 0.25] {
            let params = proposed.scaled(by: weight)
            let output = render(image, params)
            let after = try metrics(output)
            if after.clippedHighlights <= before.clippedHighlights + template.maxAddedHighlightClipping
                && after.darkPixels <= before.darkPixels + 0.01 {
                let sdrPreview = reduced(output, longestSide: 1600)
                let hdrPreview: CIImage?
                if let hdrFull = reconstructHDR(sdrEdited: output, traits: traits, parameters: params) {
                    hdrPreview = withHeadroom(reduced(hdrFull, longestSide: 1600), hdrFull.contentHeadroom)
                } else {
                    hdrPreview = nil
                }
                try writeJPEG(sdrPreview, to: preview, colorSpace: targetCS, hdrImage: hdrPreview)
                return response("preview", "Adaptive render passed tonal checks", template: template,
                                after: after, params: params, file: preview)
            }
        }
        return response("needs-review", "Candidate increased clipped highlights or very dark pixels", template: template)
    }
}

extension CGRect {
    var isFinite: Bool {
        origin.x.isFinite && origin.y.isFinite && width.isFinite && height.isFinite
    }
}
