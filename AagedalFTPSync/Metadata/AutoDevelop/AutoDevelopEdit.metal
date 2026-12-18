#include <metal_stdlib>
using namespace metal;

/// Uniform parameters matching Swift's `AutoDevelopEditParams` and Photo Agent's
/// global edit pass in `EditAdjustments.metal`.
struct AutoDevelopEditParams {
    float3x3 whiteBalanceMatrix; // Bradford-like 3x3 chromatic adaptation matrix
    float vibrance;              // -1..1
    float saturation;            // 0..2 (1 = identity)
    float lutDomainMin;          // -0.5
    float lutDomainMax;          // 8.0
    uint activeFlags;            // bit0=toneLUT, bit1=vibrance, bit2=saturation,
                                 // bit3=whiteBalance, bit7=sourceHasHDRHeadroom
    uint _pad0;
    uint _pad1;
    uint _pad2;
};

static_assert(sizeof(AutoDevelopEditParams) == 80,
              "AutoDevelopEditParams layout must match Swift MemoryLayout<AutoDevelopEditParams>.stride");

/// Roll scene-referred super-whites into SDR display range — exact match to
/// Photo Agent's `EditAdjustments.metal::sdrOutputToneMap` and
/// `AutoDevelopToneCurveGenerator.sdrOutputToneMap`.
static float sdrOutputToneMap(float x)
{
    if (x <= 0.7) return x;
    float t = min((x - 0.7) / 0.9, 1.0);
    float u = t - 1.0;
    return 1.0 + 0.3 * u * u * u;
}

kernel void autoDevelopGlobalEdit(
    texture2d<half, access::read> source [[texture(0)]],
    texture2d<half, access::write> dest [[texture(1)]],
    texture1d<float, access::sample> toneLUT [[texture(2)]],
    constant AutoDevelopEditParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= dest.get_width() || gid.y >= dest.get_height()) {
        return;
    }

    half4 srcPixel = source.read(gid);
    half3 rgb = srcPixel.rgb;

    // 1. White Balance (3x3 chromatic adaptation matrix before tonal — matches ACR & Photo Agent)
    if (params.activeFlags & (1u << 3)) {
        float3 rgbF = params.whiteBalanceMatrix * float3(rgb);
        rgb = half3(rgbF);
    }

    // 2. Tone LUT — 4096-entry 1D lookup baking Exposure, Contrast, Blacks, Shadows, Highlights, Whites
    if (params.activeFlags & (1u << 0)) {
        float range = params.lutDomainMax - params.lutDomainMin;
        constexpr sampler lutSampler(filter::linear, address::clamp_to_edge);

        float ur = (float(rgb.r) - params.lutDomainMin) / range;
        float ug = (float(rgb.g) - params.lutDomainMin) / range;
        float ub = (float(rgb.b) - params.lutDomainMin) / range;

        rgb.r = half(toneLUT.sample(lutSampler, ur).r);
        rgb.g = half(toneLUT.sample(lutSampler, ug).r);
        rgb.b = half(toneLUT.sample(lutSampler, ub).r);

        // SDR highlight desaturation — exact match to EditAdjustments.metal:266-272
        float3 rgbF = float3(rgb);
        float lum = dot(rgbF, float3(0.2126, 0.7152, 0.0722));
        float desat = smoothstep(0.85, 1.6, lum) * 0.40;
        rgb = half3(mix(rgbF, float3(lum), desat));
    }

    // 3. Vibrance: selective saturation boost on less-saturated pixels
    if (params.activeFlags & (1u << 1)) {
        half lum = dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
        half maxC = max3(rgb.r, rgb.g, rgb.b);
        half minC = min3(rgb.r, rgb.g, rgb.b);
        half sat = (maxC > (half)0.001) ? ((maxC - minC) / maxC) : (half)0.0;
        half boost = (half)params.vibrance * ((half)1.0 - sat);
        rgb = mix(half3(lum), rgb, (half)1.0 + boost);
    }

    // 4. Saturation
    if (params.activeFlags & (1u << 2)) {
        half lum = dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
        rgb = mix(half3(lum), rgb, (half)params.saturation);
    }

    // 5. SDR output tonemap for scene-referred RAW sources with HDR headroom
    if (params.activeFlags & (1u << 7)) {
        float3 rgbF = float3(rgb);
        rgb = half3(
            sdrOutputToneMap(rgbF.r),
            sdrOutputToneMap(rgbF.g),
            sdrOutputToneMap(rgbF.b)
        );
    }

    dest.write(half4(max(rgb, half3(0.0h)), half(1.0)), gid);
}
