import CoreGraphics
import CoreImage
import CoreText
import Foundation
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

/// iPhone Photos-style adjustment parameters on a -100...100 scale (sharpness 0...100).
/// Decodes legacy physical keys (exposureEV, shadowLift, highlightReduction) automatically.
struct Parameters: Codable {
    var exposure: Double = 0
    var brilliance: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var contrast: Double = 0
    var brightness: Double = 0
    var blackPoint: Double = 0
    var saturation: Double = 0
    var vibrance: Double = 0
    var warmth: Double = 0
    var tint: Double = 0
    var definition: Double = 0
    var sharpness: Double = 0

    enum CodingKeys: String, CodingKey {
        case exposure, brilliance, highlights, shadows, contrast, brightness, blackPoint
        case saturation, vibrance, warmth, tint, definition, sharpness
        case exposureEV, shadowLift, highlightReduction
    }

    init(
        exposure: Double = 0,
        brilliance: Double = 0,
        highlights: Double = 0,
        shadows: Double = 0,
        contrast: Double = 0,
        brightness: Double = 0,
        blackPoint: Double = 0,
        saturation: Double = 0,
        vibrance: Double = 0,
        warmth: Double = 0,
        tint: Double = 0,
        definition: Double = 0,
        sharpness: Double = 0
    ) {
        self.exposure = exposure
        self.brilliance = brilliance
        self.highlights = highlights
        self.shadows = shadows
        self.contrast = contrast
        self.brightness = brightness
        self.blackPoint = blackPoint
        self.saturation = saturation
        self.vibrance = vibrance
        self.warmth = warmth
        self.tint = tint
        self.definition = definition
        self.sharpness = sharpness
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let hasLegacy = c.contains(.exposureEV) || c.contains(.shadowLift) || c.contains(.highlightReduction)
        if let v = try c.decodeIfPresent(Double.self, forKey: .exposure) {
            exposure = v
        } else if let ev = try c.decodeIfPresent(Double.self, forKey: .exposureEV) {
            exposure = (ev / 0.80) * 100.0
        }
        brilliance = try c.decodeIfPresent(Double.self, forKey: .brilliance) ?? 0
        if let v = try c.decodeIfPresent(Double.self, forKey: .highlights) {
            highlights = v
        } else if let hr = try c.decodeIfPresent(Double.self, forKey: .highlightReduction) {
            highlights = -(hr / 0.45) * 100.0
        }
        if let v = try c.decodeIfPresent(Double.self, forKey: .shadows) {
            shadows = v
        } else if let sl = try c.decodeIfPresent(Double.self, forKey: .shadowLift) {
            shadows = (sl / 0.35) * 100.0
        }
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 0
        blackPoint = try c.decodeIfPresent(Double.self, forKey: .blackPoint) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
        if let v = try c.decodeIfPresent(Double.self, forKey: .vibrance) {
            // Legacy JSON stored vibrance in -0.12...0.12 alongside exposureEV
            vibrance = (hasLegacy && abs(v) <= 0.5) ? (v / 0.35) * 100.0 : v
        }
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
        definition = try c.decodeIfPresent(Double.self, forKey: .definition) ?? 0
        sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func clean(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        try c.encode(clean(exposure), forKey: .exposure)
        try c.encode(clean(brilliance), forKey: .brilliance)
        try c.encode(clean(highlights), forKey: .highlights)
        try c.encode(clean(shadows), forKey: .shadows)
        try c.encode(clean(contrast), forKey: .contrast)
        try c.encode(clean(brightness), forKey: .brightness)
        try c.encode(clean(blackPoint), forKey: .blackPoint)
        try c.encode(clean(saturation), forKey: .saturation)
        try c.encode(clean(vibrance), forKey: .vibrance)
        try c.encode(clean(warmth), forKey: .warmth)
        try c.encode(clean(tint), forKey: .tint)
        try c.encode(clean(definition), forKey: .definition)
        try c.encode(clean(sharpness), forKey: .sharpness)
    }

    func scaled(by value: Double) -> Parameters {
        Parameters(
            exposure: exposure * value,
            brilliance: brilliance * value,
            highlights: highlights * value,
            shadows: shadows * value,
            contrast: contrast * value,
            brightness: brightness * value,
            blackPoint: blackPoint * value,
            saturation: saturation * value,
            vibrance: vibrance * value,
            warmth: warmth * value,
            tint: tint * value,
            definition: definition * value,
            sharpness: sharpness * value
        )
    }

    func validated() throws {
        let bipolar = [
            exposure, brilliance, highlights, shadows, contrast,
            brightness, blackPoint, saturation, vibrance, warmth, tint, definition,
        ]
        guard bipolar.allSatisfy({ $0.isFinite && (-100...100).contains($0) }),
              sharpness.isFinite, (0...100).contains(sharpness)
        else { throw FlowError("Adjustment parameters out of bounds (-100...100, sharpness 0...100)") }
    }

    var effectiveHighlightReduction: Double {
        let fromHighlights = max(0, -highlights / 100.0 * 0.45)
        let fromBrilliance = max(0, brilliance / 100.0 * 0.15)
        return min(0.50, fromHighlights + fromBrilliance)
    }

    private func formattedSteps() -> [(String, String)] {
        let pairs: [(String, Double)] = [
            ("曝光", exposure), ("鲜明", brilliance), ("高光", highlights), ("阴影", shadows),
            ("对比", contrast), ("亮度", brightness), ("黑点", blackPoint), ("饱和", saturation),
            ("自然饱和", vibrance), ("色温", warmth), ("色调", tint), ("清晰", definition), ("锐度", sharpness),
        ]
        return pairs.compactMap { label, value in
            let rounded = Int(value.rounded())
            guard rounded != 0 else { return nil }
            let sign = rounded > 0 ? "+\(rounded)" : "\(rounded)"
            return (label, sign)
        }
    }

    func systemKeywords(planName: String?, hdrGainMap: Bool) -> [String] {
        var tags = ["jx:预览"]
        if let planName, !planName.isEmpty {
            tags.append("jx:方案=\(planName)")
        }
        for (label, sign) in formattedSteps() {
            tags.append("jx:\(label)\(sign)")
        }
        if hdrGainMap {
            tags.append("jx:HDR")
        }
        return tags
    }

    func systemCaption(planName: String?, hdrGainMap: Bool) -> String {
        let namePart = planName.map { "方案:\($0)" } ?? "方案:自定义"
        let steps = formattedSteps().map { "\($0.0)\($0.1)" }.joined(separator: " ")
        let hdrPart = hdrGainMap ? " | HDR" : ""
        if steps.isEmpty {
            return "[景序] \(namePart)\(hdrPart)"
        }
        return "[景序] \(namePart) | \(steps)\(hdrPart)"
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
    let recipe: String?
    let parameters: Parameters?
    let preview: String?
    let systemKeywords: [String]?
    let systemCaption: String?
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
        let targetHeadroom = max(1.0, traits.headroom * Float(1.0 - parameters.effectiveHighlightReduction * 0.35))
        return withHeadroom(sdrEdited.applyingGainMap(gainMap, headroom: targetHeadroom), targetHeadroom)
    }

    func reduced(_ image: CIImage, longestSide: CGFloat) -> CIImage {
        let extent = image.extent
        let base = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let scale = min(1, longestSide / max(extent.width, extent.height))
        return base.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    func watermarkOverlay(size: CGSize, text: String) -> CIImage? {
        let w = Int(size.width.rounded())
        let h = Int(size.height.rounded())
        guard w >= 120, h >= 120 else { return nil }
        let fontSize = max(14.0, min(36.0, min(size.width, size.height) * 0.024))
        let font = CTFontCreateWithName("PingFangSC-Medium" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1.0, alpha: 0.94),
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let textHeight = ascent + descent
        let padX = fontSize * 0.65
        let padY = fontSize * 0.35
        let pillW = ceil(textWidth + padX * 2)
        let pillH = ceil(textHeight + padY * 2)
        let margin = max(14.0, min(size.width, size.height) * 0.025)
        let pillX = max(8.0, CGFloat(w) - pillW - margin)
        let pillY = margin

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let cgCtx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: srgb, bitmapInfo: bitmapInfo
        ) else { return nil }
        cgCtx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        let radius = pillH / 2.0
        let path = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        cgCtx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.54))
        cgCtx.addPath(path)
        cgCtx.fillPath()
        cgCtx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
        cgCtx.setLineWidth(max(1.0, fontSize * 0.06))
        cgCtx.addPath(path)
        cgCtx.strokePath()

        cgCtx.textMatrix = .identity
        cgCtx.textPosition = CGPoint(x: pillX + padX, y: pillY + padY + descent)
        CTLineDraw(line, cgCtx)
        guard let cgImg = cgCtx.makeImage() else { return nil }
        return CIImage(cgImage: cgImg)
    }

    func previewMetadata(keywords: [String], caption: String) -> [String: Any] {
        [
            kCGImagePropertyOrientation as String: 1,
            kCGImagePropertyIPTCDictionary as String: [
                kCGImagePropertyIPTCKeywords as String: keywords,
                kCGImagePropertyIPTCCaptionAbstract as String: caption,
            ],
            kCGImagePropertyTIFFDictionary as String: [
                kCGImagePropertyTIFFImageDescription as String: caption,
                kCGImagePropertyTIFFSoftware as String: "Jingxu Photos Preview",
            ],
        ]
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

        // 1. Exposure (-100..100 -> -0.80..+0.80 EV)
        let ev = (params.exposure / 100.0) * 0.80
        if abs(ev) > 1e-4 {
            result = result.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
        }

        // 2. Shadows, Highlights, and Brilliance (smart shadow lift + highlight recovery)
        let shadowAmt = (params.shadows / 100.0) * 0.35 + (params.brilliance / 100.0) * 0.22
        let clampedShadow = max(-0.35, min(0.50, shadowAmt))
        let hlReduce = max(0, -params.highlights / 100.0 * 0.45) + max(0, params.brilliance / 100.0 * 0.18)
        let hlAmount = max(0.45, min(1.0, 1.0 - hlReduce))
        if abs(clampedShadow) > 1e-4 || abs(hlAmount - 1.0) > 1e-4 {
            result = result.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputShadowAmount": clampedShadow,
                "inputHighlightAmount": hlAmount,
            ])
        }

        // 3. Black Point & positive Highlights lift via CIToneCurve
        let bp = params.blackPoint / 100.0
        let posHL = max(0, params.highlights / 100.0)
        if abs(bp) > 1e-3 || posHL > 1e-3 {
            let p0 = bp >= 0 ? CIVector(x: bp * 0.06, y: 0.0) : CIVector(x: 0.0, y: -bp * 0.05)
            let p1 = CIVector(x: 0.25, y: max(0.05, min(0.45, 0.25 - bp * 0.035)))
            let p2 = CIVector(x: 0.50, y: 0.50)
            let p3 = CIVector(x: 0.75, y: min(0.95, 0.75 + posHL * 0.055))
            let p4 = CIVector(x: 1.0, y: 1.0)
            result = result.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": p0, "inputPoint1": p1, "inputPoint2": p2, "inputPoint3": p3, "inputPoint4": p4,
            ])
        }

        // 4. Brightness, Contrast, Saturation (+ subtle Brilliance midtone pop)
        let bri = (params.brightness / 100.0) * 0.12 + (params.brilliance / 100.0) * 0.025
        let con = 1.0 + (params.contrast / 100.0) * 0.28 + (params.brilliance / 100.0) * 0.06
        let sat = 1.0 + (params.saturation / 100.0) * 0.35
        if abs(bri) > 1e-4 || abs(con - 1.0) > 1e-4 || abs(sat - 1.0) > 1e-4 {
            result = result.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: max(-0.20, min(0.20, bri)),
                kCIInputContrastKey: max(0.65, min(1.38, con)),
                kCIInputSaturationKey: max(0.55, min(1.45, sat)),
            ])
        }

        // 5. Vibrance (-100..100 -> -0.35..+0.35)
        let vib = (params.vibrance / 100.0) * 0.35
        if abs(vib) > 1e-4 {
            result = result.applyingFilter("CIVibrance", parameters: ["inputAmount": vib])
        }

        // 6. Warmth & Tint (CITemperatureAndTint)
        if abs(params.warmth) > 0.1 || abs(params.tint) > 0.1 {
            let srcTemp = max(3500.0, min(9500.0, 6500.0 + params.warmth * 14.0))
            let srcTint = -params.tint * 0.45
            result = result.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: srcTemp, y: srcTint),
                "inputTargetNeutral": CIVector(x: 6500.0, y: 0.0),
            ])
        }

        // 7. Definition (local micro-contrast) & Sharpness
        if params.definition > 0.5 {
            let intensity = (params.definition / 100.0) * 0.35
            result = result.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 18.0,
                kCIInputIntensityKey: intensity,
            ])
        }
        if params.sharpness > 0.5 {
            let sharp = (params.sharpness / 100.0) * 0.55
            result = result.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: sharp,
                kCIInputRadiusKey: 1.6,
            ])
        }
        return result
    }

    private func linear(_ sRGBValue: Double) -> Double {
        sRGBValue <= 0.04045 ? sRGBValue / 12.92 : pow((sRGBValue + 0.055) / 1.055, 2.4)
    }

    private func tune(_ template: Template, before: Metrics, light: String) -> Parameters {
        let neededEV = log2(linear(template.targetMedian) / max(linear(before.p50), 0.01))
        let room = min(1, max(0, (0.99 - before.p95) / 0.22))
        let cap = template.maxExposureEV * room
        let rawEV = min(cap, max(-min(0.15, cap), neededEV))
        let ev = (light == "sunset" || light == "backlit") ? max(0, rawEV) * 0.5 : rawEV
        let shadows = min(template.maxShadowLift, max(0, 0.20 - before.p10) * 0.7)
        let highlights = min(template.maxHighlightReduction, max(0, before.p95 - 0.79) * 0.9)
        return Parameters(
            exposure: (ev / 0.80) * 100.0,
            highlights: -(highlights / 0.45) * 100.0,
            shadows: (shadows / 0.35) * 100.0,
            vibrance: (template.vibrance / 0.35) * 100.0
        )
    }

    private func writeAnnotatedPreview(
        sdrOutput: CIImage,
        original: CIImage,
        traits: ImageTraits,
        params: Parameters,
        planName: String?,
        to preview: URL
    ) throws -> ([String], String) {
        let targetCS = outputColorSpace(for: original)
        var sdrPreview = reduced(sdrOutput, longestSide: 1600)
        var hdrPreview: CIImage?
        if let hdrFull = reconstructHDR(sdrEdited: sdrOutput, traits: traits, parameters: params) {
            hdrPreview = withHeadroom(reduced(hdrFull, longestSide: 1600), hdrFull.contentHeadroom)
        }
        let watermarkText = planName.map { "景序 · 预览 · \($0)" } ?? "景序 · 预览"
        if let overlay = watermarkOverlay(size: sdrPreview.extent.size, text: watermarkText) {
            sdrPreview = overlay.composited(over: sdrPreview)
            if let hp = hdrPreview {
                hdrPreview = withHeadroom(overlay.composited(over: hp), hp.contentHeadroom)
            }
        }
        let sysKeywords = params.systemKeywords(planName: planName, hdrGainMap: traits.hdrGainMap)
        let sysCaption = params.systemCaption(planName: planName, hdrGainMap: traits.hdrGainMap)
        let meta = previewMetadata(keywords: sysKeywords, caption: sysCaption)
        try writeJPEG(sdrPreview.settingProperties(meta), to: preview, colorSpace: targetCS, hdrImage: hdrPreview)
        return (sysKeywords, sysCaption)
    }

    func analyze(
        _ image: CIImage,
        traits: ImageTraits,
        templates: [Template],
        customParameters: Parameters? = nil,
        recipeName: String? = nil,
        includeBalanced: Bool,
        forceLandscape: Bool,
        preview: URL
    ) throws -> Assessment {
        let before = try metrics(image)
        let labels = try labels(image)
        let terrain = terrain(from: labels) ?? ((forceLandscape || customParameters != nil) ? "landscape" : nil)
        let lighting = light(from: labels, before)
        func response(
            _ decision: String,
            _ reason: String,
            template: Template? = nil,
            recipe: String? = recipeName,
            after: Metrics? = nil,
            params: Parameters? = nil,
            file: URL? = nil,
            sysKeywords: [String]? = nil,
            sysCaption: String? = nil
        ) -> Assessment {
            Assessment(
                decision: decision, reason: reason, terrain: terrain, light: lighting, labels: labels,
                before: before, after: after, template: template?.id, recipe: recipe,
                parameters: params, preview: file?.path,
                systemKeywords: sysKeywords, systemCaption: sysCaption,
                hdr: traits.hdr, hdrGainMap: traits.hdrGainMap, raw: traits.raw
            )
        }

        if let customParameters {
            try customParameters.validated()
            let planName = recipeName ?? "custom"
            let output = render(image, customParameters)
            let after = try metrics(output)
            let (sysKW, sysCap) = try writeAnnotatedPreview(
                sdrOutput: output, original: image, traits: traits,
                params: customParameters, planName: planName, to: preview
            )
            return response(
                "preview", "Rendered with explicit iPhone-style parameters",
                recipe: planName, after: after, params: customParameters,
                file: preview, sysKeywords: sysKW, sysCaption: sysCap
            )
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
        for weight in [1.0, 0.5, 0.25] {
            let params = proposed.scaled(by: weight)
            let output = render(image, params)
            let after = try metrics(output)
            if after.clippedHighlights <= before.clippedHighlights + template.maxAddedHighlightClipping
                && after.darkPixels <= before.darkPixels + 0.01 {
                let (sysKW, sysCap) = try writeAnnotatedPreview(
                    sdrOutput: output, original: image, traits: traits,
                    params: params, planName: template.id, to: preview
                )
                return response(
                    "preview", "Adaptive render passed tonal checks",
                    template: template, after: after, params: params,
                    file: preview, sysKeywords: sysKW, sysCaption: sysCap
                )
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
