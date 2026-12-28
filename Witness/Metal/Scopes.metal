#include <metal_stdlib>
using namespace metal;

// GPU scope accumulation kernel (histogram, luma waveform, RGB parade).
// Flat outBuf layout: 4 * 128 + 4 * 128 * 64 = 33280 uint32s (133120 bytes),
// zero-filled via blit encoder prior to dispatch.
//   [0, 128)           histR[128]
//   [128, 256)         histG[128]
//   [256, 384)         histB[128]
//   [384, 512)         histL[128]
//   [512, 8704)        waveL[128 * 64]  (yBin * 128 + xBin; yBin 0 = 0 IRE, 63 = 100 IRE)
//   [8704, 16896)      waveR[128 * 64]
//   [16896, 25088)     waveG[128 * 64]
//   [25088, 33280)     waveB[128 * 64]

constant uint scope_bins = 128;
constant uint scope_wave_w = 128;
constant uint scope_wave_h = 64;

constant uint scope_offset_hist_r = 0u;
constant uint scope_offset_hist_g = 128u;
constant uint scope_offset_hist_b = 256u;
constant uint scope_offset_hist_l = 384u;
constant uint scope_offset_wave_l = 512u;
constant uint scope_offset_wave_r = 512u + 8192u;
constant uint scope_offset_wave_g = 512u + 16384u;
constant uint scope_offset_wave_b = 512u + 24576u;

constant float3 scope_luma_weights = float3(0.2126f, 0.7152f, 0.0722f);

enum scope_Mode : uint {
    scope_mode_off = 0u,
    scope_mode_histogram = 1u,
    scope_mode_waveform = 2u,
    scope_mode_parade = 3u
};

// x = texWidth, y = texHeight, z = mode (1 = histogram, 2 = waveform, 3 = parade), w = reserved.
struct scope_Params {
    uint4 dimsAndMode;
};

// IEEE-754 binary32 NaN check that remains exact when Metal fast-math is enabled.
static inline bool scope_has_nan(float3 v) {
    const uint3 mag = uint3(
        as_type<uint>(v.x),
        as_type<uint>(v.y),
        as_type<uint>(v.z)
    ) & uint3(0x7FFFFFFFu);
    return any(mag > uint3(0x7F800000u));
}

// Equal-width quantization over [0, 1] into [0, binCount - 1] (no combing on 8/10-bit inputs).
static inline uint scope_to_bin(float value, uint binCount) {
    const float clamped = clamp(value, 0.0f, 1.0f);
    const uint bin = uint(clamped * float(binCount));
    return min(bin, binCount - 1u);
}

static inline void scope_bump(device atomic_uint *outBuf, uint index) {
    atomic_fetch_add_explicit(outBuf + index, 1u, memory_order_relaxed);
}

kernel void scope_accumulate(
    texture2d<float, access::read> src [[texture(0)]],
    device atomic_uint *outBuf [[buffer(0)]],
    constant scope_Params &params [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    const uint mode = params.dimsAndMode.z;
    if (mode == scope_mode_off || mode > scope_mode_parade) {
        return;
    }

    const uint w = min(params.dimsAndMode.x, src.get_width());
    const uint h = min(params.dimsAndMode.y, src.get_height());
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    const float3 raw = src.read(gid).rgb;
    if (scope_has_nan(raw)) {
        return;
    }

    const float3 rgb = clamp(raw, 0.0f, 1.0f);

    switch (mode) {
        case scope_mode_histogram: {
            const float luma = dot(rgb, scope_luma_weights);
            scope_bump(outBuf, scope_offset_hist_r + scope_to_bin(rgb.r, scope_bins));
            scope_bump(outBuf, scope_offset_hist_g + scope_to_bin(rgb.g, scope_bins));
            scope_bump(outBuf, scope_offset_hist_b + scope_to_bin(rgb.b, scope_bins));
            scope_bump(outBuf, scope_offset_hist_l + scope_to_bin(luma, scope_bins));
            break;
        }
        case scope_mode_waveform: {
            const float luma = dot(rgb, scope_luma_weights);
            const uint xBin = min((gid.x * scope_wave_w) / w, scope_wave_w - 1u);
            const uint yBin = scope_to_bin(luma, scope_wave_h);
            scope_bump(outBuf, scope_offset_wave_l + yBin * scope_wave_w + xBin);
            scope_bump(outBuf, scope_offset_hist_l + scope_to_bin(luma, scope_bins));
            break;
        }
        case scope_mode_parade: {
            const uint xBin = min((gid.x * scope_wave_w) / w, scope_wave_w - 1u);
            const uint yR = scope_to_bin(rgb.r, scope_wave_h);
            const uint yG = scope_to_bin(rgb.g, scope_wave_h);
            const uint yB = scope_to_bin(rgb.b, scope_wave_h);
            scope_bump(outBuf, scope_offset_wave_r + yR * scope_wave_w + xBin);
            scope_bump(outBuf, scope_offset_wave_g + yG * scope_wave_w + xBin);
            scope_bump(outBuf, scope_offset_wave_b + yB * scope_wave_w + xBin);
            break;
        }
        default:
            break;
    }
}
