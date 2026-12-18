import CoreGraphics
import Foundation

/// Minimal Camera Raw settings subset produced by Auto Draft (matches Adobe Camera Raw
/// Process Version 2012 / 15.4 and Aagedal Photo Agent's `CameraRawSettings`).
struct AutoDevelopCameraRawSettings: Codable, Hashable, Sendable {
    var version: String?
    var processVersion: String?
    var whiteBalance: String?
    var temperature: Int?
    var tint: Int?
    var incrementalTemperature: Int?
    var incrementalTint: Int?
    var exposure2012: Double?
    var contrast2012: Int?
    var highlights2012: Int?
    var shadows2012: Int?
    var whites2012: Int?
    var blacks2012: Int?
    var saturation: Int?
    var vibrance: Int?
    var hasSettings: Bool?
    var hdrEditMode: Int?
    /// Render-time flags only (never persisted).
    var sourceHasHDRHeadroom: Bool?
    var asShotNeutralTemperature: Double?
    var asShotNeutralTint: Double?

    private enum CodingKeys: String, CodingKey {
        case version, processVersion, whiteBalance, temperature, tint
        case incrementalTemperature, incrementalTint
        case exposure2012, contrast2012, highlights2012, shadows2012, whites2012, blacks2012
        case saturation, vibrance, hasSettings, hdrEditMode
    }

    var hasDevelopAdjustments: Bool {
        let hasNonAsShotWhiteBalance = whiteBalance.map {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed.lowercased() != "as shot"
        } ?? false
        return hasNonAsShotWhiteBalance
            || temperature != nil
            || tint != nil
            || incrementalTemperature != nil
            || incrementalTint != nil
            || exposure2012 != nil
            || contrast2012 != nil
            || highlights2012 != nil
            || shadows2012 != nil
            || whites2012 != nil
            || blacks2012 != nil
            || saturation != nil
            || vibrance != nil
    }

    var isEmpty: Bool {
        version == nil
            && processVersion == nil
            && whiteBalance == nil
            && !hasDevelopAdjustments
            && hasSettings == nil
            && hdrEditMode == nil
    }

    func resolvedWhiteBalanceTarget(
        absoluteDefaultTemperature: Double = 6_500,
        absoluteDefaultTint: Double = 0
    ) -> (temperature: Double, tint: Double)? {
        if whiteBalance == "As Shot" { return nil }

        let hasAbsoluteWhiteBalance = temperature != nil || tint != nil

        let resolvedTemperature: Double?
        if let temperature {
            resolvedTemperature = Double(temperature)
        } else if let incrementalTemperature {
            resolvedTemperature = 6_500 + (Double(incrementalTemperature) * (5_000.0 / 150.0))
        } else if hasAbsoluteWhiteBalance {
            resolvedTemperature = absoluteDefaultTemperature
        } else {
            resolvedTemperature = nil
        }

        let resolvedTint: Double?
        if let tint {
            resolvedTint = Double(tint)
        } else if let incrementalTint {
            resolvedTint = Double(incrementalTint)
        } else if hasAbsoluteWhiteBalance {
            resolvedTint = absoluteDefaultTint
        } else {
            resolvedTint = nil
        }

        guard resolvedTemperature != nil || resolvedTint != nil else { return nil }
        let finalTemperature = min(max(resolvedTemperature ?? 6_500, 2_000), 50_000)
        let finalTint = min(max(resolvedTint ?? 0, -150), 150)
        return (temperature: finalTemperature, tint: finalTint)
    }
}

/// Optional semantic scene advice type kept compatible with Photo Agent's `AutoDevelopDraftService`.
/// FTP Sync runs Vision-only Fast/Advanced modes without a local VLM runtime.
struct AutoDevelopVLMGuidance: Equatable, Sendable {
    enum LightingMood: String, Codable, Equatable, Sendable {
        case neutral
        case warmGolden = "warm_golden"
        case coolShade = "cool_shade"
        case mixed
        case coloredStage = "colored_stage"
        case lowKey = "low_key"
    }

    enum SkinToneBand: String, Codable, Equatable, Sendable {
        case none, light, medium, deep
    }

    enum ExposureHint: String, Codable, Equatable, Sendable {
        case darker, neutral, brighter
    }

    enum WBHint: String, Codable, Equatable, Sendable {
        case cooler, neutral, warmer
    }

    var lighting: LightingMood = .neutral
    var skinTone: SkinToneBand = .none
    var exposureHint: ExposureHint = .neutral
    var wbHint: WBHint = .neutral
    var unsure: Bool = false
    var reason: String? = nil
}

struct AutoDevelopVLMAdvisor: Sendable {
    private let runner: @Sendable (CGImage) async -> AutoDevelopVLMGuidance?

    init(runner: @escaping @Sendable (CGImage) async -> AutoDevelopVLMGuidance?) {
        self.runner = runner
    }

    static let disabled = AutoDevelopVLMAdvisor { _ in nil }

    func advise(_ cgImage: CGImage) async -> AutoDevelopVLMGuidance? {
        await runner(cgImage)
    }
}

/// ACR Process Version 2012 1D tone LUT matching Photo Agent's `ToneCurveGenerator`.
struct AutoDevelopToneCurveGenerator: Sendable {
    static let lutSize = 4096
    static let domainMin: Float = -0.5
    static let domainMax: Float = 8.0

    static func generateLUT(
        settings: AutoDevelopCameraRawSettings?,
        includeOutputToneMap: Bool = false
    ) -> [Float] {
        let range = domainMax - domainMin

        let ev = Float(settings?.exposure2012 ?? 0)
        let contrast = Float(settings?.contrast2012 ?? 0) / 100.0
        let blacks = Float(settings?.blacks2012 ?? 0) / 100.0
        let shadows = Float(settings?.shadows2012 ?? 0) / 100.0
        let highlights = Float(settings?.highlights2012 ?? 0) / 100.0
        let whites = Float(settings?.whites2012 ?? 0) / 100.0
        let isHDR = (settings?.hdrEditMode ?? 0) == 1

        var lut = [Float](repeating: 0, count: lutSize)

        for i in 0..<lutSize {
            let t = Float(i) / Float(lutSize - 1)
            var x = domainMin + t * range

            // 1. Exposure + progressive highlight compression.
            x *= exp2f(ev)
            if ev > 0.001 {
                if isHDR {
                    let threshold: Float = 2.0
                    let strength: Float = 1.0 / (domainMax - threshold)
                    let overshoot = max(Float(0), x - threshold)
                    if overshoot > 0 {
                        x = threshold + overshoot / (1.0 + overshoot * strength)
                    }
                } else {
                    let threshold: Float = 0.7
                    let strength: Float = 1.0 + ev * 0.45
                    let overshoot = max(Float(0), x - threshold)
                    if overshoot > 0 {
                        x = threshold + overshoot / (1.0 + overshoot * strength)
                    }
                }
            }

            // 2. Contrast: parametric sigmoid centered at 0.5.
            if abs(contrast) > 0.001 {
                let centered = x - 0.5
                let falloff = min(4.0 * centered * centered, 1.0)
                let gain = 1.0 + contrast * 0.7 * (1.0 - falloff)
                x = 0.5 + centered * max(gain, 0.1)
            }

            // 3. Blacks: tapered shadow-region adjustment in sqrt-space.
            if abs(blacks) > 0.001 {
                let px = sqrtf(max(Float(0), x))
                let boundary: Float = blacks < 0 ? 0.50 : 0.35
                let amplitude: Float = blacks < 0 ? 0.14 : 0.10
                let shadowRegion = max(Float(0), 1.0 - px / boundary)
                let delta = blacks * amplitude * shadowRegion
                let pxNew = max(Float(0), px + delta)
                x = pxNew * pxNew
            }

            // 4. Shadows: Gaussian-weighted lift in sqrt-space.
            if abs(shadows) > 0.001 {
                let px = sqrtf(max(Float(0), x))
                let center: Float = 0.15
                let width: Float = 0.15
                let dist = (px - center) / width
                let delta = shadows * 0.08 * expf(-0.5 * dist * dist)
                let pxNew = max(Float(0), px + delta)
                x = pxNew * pxNew
            }

            // 5. Highlights: one-sided smooth ramp above knee.
            if abs(highlights) > 0.001 {
                let knee: Float = 0.15
                if x > knee {
                    let t = min((x - knee) / 0.85, 1.0)
                    let weight = t * t * (3.0 - 2.0 * t) * (1.0 - t * t * 0.3)
                    x += highlights * 0.30 * weight
                }
            }

            // 6. Whites: upper tone range (sRGB ~75-100%).
            if abs(whites) > 0.001 {
                let knee: Float = 0.45
                if x > knee {
                    let t = (x - knee) / (1.0 - knee)
                    let tClamped = min(t, 2.0)
                    if whites > 0 {
                        let tSat = min(tClamped, 1.0)
                        let weight = tSat * tSat * (3.0 - 2.0 * tSat)
                        x += whites * 1.2 * weight
                    } else {
                        let pull = sqrtf(tClamped) * 0.25
                        x -= abs(whites) * pull * (1.0 - knee)
                    }
                }
            }

            if includeOutputToneMap && !isHDR && settings?.sourceHasHDRHeadroom == true {
                x = sdrOutputToneMap(x)
            }

            lut[i] = x
        }

        return lut
    }

    static func isIdentity(settings: AutoDevelopCameraRawSettings?) -> Bool {
        guard let s = settings else { return true }
        let hasExposureAdjustment = s.exposure2012.map { abs($0) >= 0.0001 } ?? false
        return !hasExposureAdjustment
            && (s.contrast2012 ?? 0) == 0
            && (s.highlights2012 ?? 0) == 0
            && (s.shadows2012 ?? 0) == 0
            && (s.whites2012 ?? 0) == 0
            && (s.blacks2012 ?? 0) == 0
    }

    static func sdrOutputToneMap(_ x: Float) -> Float {
        guard x > 0.7 else { return x }
        let t = min((x - 0.7) / 0.9, 1.0)
        let u = t - 1.0
        return 1.0 + 0.3 * u * u * u
    }

    /// Samples the LUT at 5 evenly-spaced points in [0, 1] for CIToneCurve fallback approximation.
    static func sampleForToneCurve(_ lut: [Float]) -> [(x: CGFloat, y: CGFloat)] {
        let range = domainMax - domainMin

        return [Float(0.0), 0.25, 0.5, 0.75, 1.0].map { x in
            let t = (x - domainMin) / range
            let fIndex = t * Float(lutSize - 1)
            let i0 = min(max(Int(fIndex), 0), lutSize - 2)
            let i1 = i0 + 1
            let frac = fIndex - Float(i0)
            let y = lut[i0] * (1.0 - frac) + lut[i1] * frac
            return (x: CGFloat(x), y: CGFloat(y))
        }
    }
}
