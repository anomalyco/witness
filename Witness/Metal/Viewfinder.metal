#include <metal_stdlib>
using namespace metal;

// ============================================================================
// Witness v2 — Viewfinder & Procedural Studio Shaders (Viewfinder.metal)
//
// All file-scope symbols strictly use the `vf_` prefix.
// Uniform structs contain ONLY `float4` and `uint4` (16-byte size/stride/align)
// so Swift `SIMD4<Float>` / `SIMD4<UInt32>` layouts match byte-for-byte with
// zero implicit padding or matrix-transpose ambiguity.
// ============================================================================

// MARK: - Shared Vertex Output & Uniforms

struct vf_VertexOut {
    float4 position [[position]];
    float2 uv; // Upright normalized UV: (0, 0) = top-left, (1, 1) = bottom-right.
};

/// Uniform buffer for `vf_vertex` and `vf_fragment`.
/// Total size: 12 * 16 = 192 bytes (alignment 16).
struct vf_Uniforms {
    // Offset 0: NDC quad transform for aspect-fit / aspect-fill.
    //   .x = scaleX (1 = full, <1 = pillarbox, >1 = fill/crop)
    //   .y = scaleY (1 = full, <1 = letterbox, >1 = fill/crop)
    //   .z = offsetX (typically 0)
    //   .w = offsetY (typically 0)
    float4 quadScale;

    // Offset 16: Input pixel layout & color pipeline selectors.
    //   .x = inputKind: 0 = bi-planar YCbCr (tex0=Y, tex1=CbCr), 1 = single-plane RGB (tex0)
    //   .y = space: 0 = appleLog, 1 = appleLog2, 2 = hlgBT2020, 3 = pqBT2020,
    //               4 = p3D65, 5 = rec709, 6 = linear
    //   .z = look: 0 = rec709, 1 = agx, 2 = agxPunchy, 3 = raw, 4 = customLUT
    //   .w = lutKind: 0 = none (falls back to rec709), 1 = 1D (lut1D), 2 = 3D (lut3D)
    uint4 formatFlags;

    // Offset 32: Orientation & pass flags.
    //   .x = sensorRotationDeg: clockwise rotation to stand upright (0, 90, 180, or 270)
    //   .y = isMirrored: 1 = horizontal mirror in upright space (front camera), 0 = off
    //   .z = cleanOnly: 1 = skip all overlays & dither (e.g. 256x144 scope source), 0 = full
    //   .w = reduceMotion: 1 = disable animated zebra drift, 0 = animate
    uint4 transformFlags;

    // Offset 48: Monitoring overlay toggles (0 = off, 1 = on).
    //   .x = falseColor
    //   .y = zebras
    //   .z = zebraRGB (1 = max(R,G,B) >= threshold, 0 = luma >= threshold)
    //   .w = peaking
    uint4 overlayFlags;

    // Offset 64: Depth / LiDAR confidence overlay flags (0 = off, 1 = on).
    //   .x = showConfidence
    //   .y = hasDepth (tex4 holds metric depth in metres)
    //   .z = hasConf (tex5 holds uint confidence 0=low, 1=med, 2=high)
    //   .w = hasSimDepth (tex0.a holds simulated metric depth in metres)
    uint4 depthFlags;

    // Offset 80: Miscellaneous integer parameters.
    //   .x = peakingColor: 0 = green (#30D158), 1 = red (#FF453A), 2 = cyan (#64D2FF), 3 = white (#F2F2EF)
    //   .y = lutSize: N (2..65 for 3D, 2..4096 for 1D; 0 = infer from texture width)
    //   .z = depthIsUpright: 0 = depthTex/confTex share raw sensor rotation, 1 = already upright
    //   .w = isSRGBTransfer: 1 = sRGB EOTF for SDR P3-D65/Rec.709, 0 = Rec.709 inverse OETF
    uint4 miscFlags;

    // Offset 96: YCbCr code-value scaling & offsets (used when inputKind == 0).
    //   .x = codeScale (8-bit: 255.0; 10-bit MSB-aligned r16Unorm: 65535.0 / 64.0)
    //   .y = yOffset   (8-bit TV: 16, full: 0; 10-bit TV: 64, full: 0)
    //   .z = yRange    (8-bit TV: 219, full: 255; 10-bit TV: 876, full: 1023)
    //   .w = cOffset   (8-bit: 128; 10-bit: 512)
    float4 ycbcrScaleOffset;

    // Offset 112: YCbCr chroma range & luma matrix weights.
    //   .x = cRange (8-bit TV: 224, full: 255; 10-bit TV: 896, full: 1023)
    //   .y = Kr (BT.601: 0.299, BT.709: 0.2126, BT.2020: 0.2627)
    //   .z = Kb (BT.601: 0.114, BT.709: 0.0722, BT.2020: 0.0593)
    //   .w = reserved (0)
    float4 ycbcrChroma;

    // Offset 128: Chroma siting offset in raw normalized UV, added when sampling tex1 (CbCr).
    //   .x = offsetU (e.g. +0.5 / lumaWidth for left/topLeft siting)
    //   .y = offsetV (e.g. +0.5 / lumaHeight for topLeft 4:2:0, 0 for left/center/4:2:2)
    //   .z = reserved (0)
    //   .w = reserved (0)
    float4 chromaOffset;

    // Offset 144: Continuous overlay parameters.
    //   .x = zebraThreshold (0.05..1.0, default 0.95)
    //   .y = peakingSensitivity (0.1..1.0, default 0.5)
    //   .z = time (seconds, for gentle zebra drift)
    //   .w = depthMaxMeters (<= 0 defaults to 5.0)
    float4 overlayParams;

    // Offset 160: Custom .cube LUT DOMAIN_MIN.
    //   .xyz = domainMin (default 0, 0, 0), .w = reserved (0)
    float4 lutDomainMin;

    // Offset 176: Custom .cube LUT DOMAIN_MAX.
    //   .xyz = domainMax (default 1, 1, 1), .w = reserved (0)
    float4 lutDomainMax;
};

/// Uniform buffer for `vf_sim_fragment` (simulated VFX-studio loft scene).
/// Total size: 9 * 16 = 144 bytes (alignment 16).
struct vf_SimUniforms {
    // Offset 0: Render-target dimensions & lens FOV.
    //   .x = width in pixels
    //   .y = height in pixels
    //   .z = aspect (width / height; <= 0 computes x / y)
    //   .w = fovYRad (vertical field of view in radians)
    float4 viewport;

    // Offset 16: Time, exposure, and LiDAR scan-wire control.
    //   .x = time (seconds)
    //   .y = exposureGain (linear multiplier; 1.0 = nominal)
    //   .z = scanWire (0 = off, > 0.5 = world-space LiDAR triangulation wireframe, 0..1 strength)
    //   .w = reserved (0)
    float4 timing;

    // Offset 32: Linear RGB white-balance multiplier relative to 5600K.
    //   .xyz = wbScale (nominal 1, 1, 1), .w = reserved (0)
    float4 wbScale;

    // Offset 48: Spherical probe / HDRI camera-pivot offset angles in degrees.
    //   .x = azimuthDeg (yaw), .y = elevationDeg (pitch), .z = reserved (0), .w = reserved (0)
    float4 probeAngles;

    // Offset 64: Output encoding & camera framing mode.
    //   .x = colorSpace: 0 = appleLog (BT.2020), 1 = appleLog2 (AWG), 2 = hlgBT2020,
    //                    3 = pqBT2020, 4 = p3D65, 5 = rec709, 6 = linear
    //   .y = sceneMode: 0 = standard, 1 = scanLidar, 2 = scanObject, 3 = scanRoom, 4 = probe/HDRI
    //   .z = isFront (0 or 1)
    //   .w = isSecondary (0 or 1; reverse wide-angle PiP view)
    uint4 modeFlags;

    // Offset 80: Motion & scan-state flags.
    //   .x = reduceMotion (0 or 1)
    //   .y = isScanning (0 or 1; gently accents scan sweep pulse when scanWire > 0.5)
    //   .z = frameIndex (monotonic counter for fine film grain; 0 = derive from time)
    //   .w = reserved (0)
    uint4 extraFlags;

    // Offsets 96, 112, 128: Row-major 3x3 linear BT.709 -> target-gamut matrix
    // (from Swift `ColorScience.*.inverse`). Multiply via dot(row.xyz, v). .w = 0.
    float4 bt709ToTargetRow0;
    float4 bt709ToTargetRow1;
    float4 bt709ToTargetRow2;
};

// MARK: - Samplers & Color-Science Constants (matching ColorScience.swift)

constexpr sampler vf_linear_sampler(coord::normalized, address::clamp_to_edge, filter::linear);

constant float vf_pi = 3.14159265f;
constant float3 vf_luma709 = float3(0.2126f, 0.7152f, 0.0722f);
constant float3 vf_luma2020 = float3(0.2627f, 0.6780f, 0.0593f);

// Apple Log / Apple Log 2 transfer curve constants (ACES CSC.Apple.AppleLog2_to_ACES.ctl).
constant float vf_al_r0 = -0.05641088f;
constant float vf_al_rt = 0.01f;
constant float vf_al_c = 47.28711236f;
constant float vf_al_beta = 0.00964052f;
constant float vf_al_gamma = 0.08550479f;
constant float vf_al_delta = 0.69336945f;
constant float vf_al_pt = 47.28711236f * (0.01f + 0.05641088f) * (0.01f + 0.05641088f);

// ITU-R BT.2100 HLG constants.
constant float vf_hlg_a = 0.17883277f;
constant float vf_hlg_b = 0.28466892f;
constant float vf_hlg_c = 0.55991073f;

// SMPTE ST 2084 PQ constants.
constant float vf_pq_m1 = 0.1593017578125f;
constant float vf_pq_m2 = 78.84375f;
constant float vf_pq_c1 = 0.8359375f;
constant float vf_pq_c2 = 18.8515625f;
constant float vf_pq_c3 = 18.6875f;

// Exact D65 RGB->RGB 3x3 matrices stored as ROWS (matching ColorScience.swift).
constant float3 vf_awg_to_709_r0 = float3( 1.7072804f, -0.5190199f, -0.1882605f);
constant float3 vf_awg_to_709_r1 = float3(-0.1250107f,  1.3146624f, -0.1896516f);
constant float3 vf_awg_to_709_r2 = float3(-0.0436243f, -0.1912144f,  1.2348387f);

constant float3 vf_bt2020_to_709_r0 = float3( 1.6604910f, -0.5876411f, -0.0728499f);
constant float3 vf_bt2020_to_709_r1 = float3(-0.1245505f,  1.1328999f, -0.0083494f);
constant float3 vf_bt2020_to_709_r2 = float3(-0.0181508f, -0.1005789f,  1.1187297f);

constant float3 vf_p3_to_709_r0 = float3( 1.2249402f, -0.2249402f, 0.0000000f);
constant float3 vf_p3_to_709_r1 = float3(-0.0420570f,  1.0420570f, 0.0000000f);
constant float3 vf_p3_to_709_r2 = float3(-0.0196376f, -0.0786360f, 1.0982736f);

constant float3 vf_agx_inset_r0 = float3(0.842479062253094f, 0.0784335999999992f, 0.0792237451477643f);
constant float3 vf_agx_inset_r1 = float3(0.0423282422610123f, 0.878468636469772f, 0.0791661274605434f);
constant float3 vf_agx_inset_r2 = float3(0.0423756549057051f, 0.0784336f,         0.879142973793104f);

constant float3 vf_agx_outset_r0 = float3( 1.19687900512017f,   -0.098020881148337f, -0.0990297440797205f);
constant float3 vf_agx_outset_r1 = float3(-0.0528968517574562f,  1.15190312990417f,  -0.0989611768448433f);
constant float3 vf_agx_outset_r2 = float3(-0.0529716355144438f, -0.0980434501171241f, 1.15107367264116f);

// MARK: - Math & Color-Science Helpers

// IEEE-754 binary32 finiteness checks that remain exact when MTL_FAST_MATH is enabled.
static inline bool vf_is_finite(float x) {
    return (as_type<uint>(x) & 0x7F800000u) != 0x7F800000u;
}

static inline bool3 vf_is_finite(float3 v) {
    return bool3(vf_is_finite(v.x), vf_is_finite(v.y), vf_is_finite(v.z));
}

static inline float vf_max3(float3 v) {
    return max(v.x, max(v.y, v.z));
}

static inline float vf_pow5(float x) {
    float c = clamp(x, 0.0f, 1.0f);
    float c2 = c * c;
    return c2 * c2 * c;
}

static inline float vf_pow_pos(float x, float e) {
    return x > 0.0f ? pow(max(x, 1e-8f), e) : 0.0f;
}

static inline float3 vf_pow3_pos(float3 x, float e) {
    return float3(vf_pow_pos(x.x, e), vf_pow_pos(x.y, e), vf_pow_pos(x.z, e));
}

static inline float3 vf_mul3x3_rows(float3 r0, float3 r1, float3 r2, float3 v) {
    return float3(dot(r0, v), dot(r1, v), dot(r2, v));
}

static inline float3 vf_safe_norm(float3 v, float3 fallback) {
    float l2 = dot(v, v);
    return l2 > 1e-12f ? v * rsqrt(l2) : fallback;
}

static inline float3 vf_safe_inv_dir(float3 rd) {
    return float3(
        abs(rd.x) > 1e-7f ? (1.0f / rd.x) : (rd.x >= 0.0f ? 1e7f : -1e7f),
        abs(rd.y) > 1e-7f ? (1.0f / rd.y) : (rd.y >= 0.0f ? 1e7f : -1e7f),
        abs(rd.z) > 1e-7f ? (1.0f / rd.z) : (rd.z >= 0.0f ? 1e7f : -1e7f)
    );
}

static inline float vf_apple_log_to_linear_1(float x) {
    float xc = min(x, 1.5f);
    if (xc >= vf_al_pt) {
        return exp2((xc - vf_al_delta) / vf_al_gamma) - vf_al_beta;
    } else if (xc >= 0.0f) {
        return sqrt(max(xc / vf_al_c, 0.0f)) + vf_al_r0;
    }
    return vf_al_r0;
}

static inline float3 vf_apple_log_to_linear(float3 v) {
    return float3(
        vf_apple_log_to_linear_1(v.x),
        vf_apple_log_to_linear_1(v.y),
        vf_apple_log_to_linear_1(v.z)
    );
}

static inline float vf_linear_to_apple_log_1(float r) {
    if (r >= vf_al_rt) {
        return vf_al_gamma * log2(max(r + vf_al_beta, 1e-10f)) + vf_al_delta;
    } else if (r >= vf_al_r0) {
        float d = r - vf_al_r0;
        return vf_al_c * d * d;
    }
    return 0.0f;
}

static inline float3 vf_linear_to_apple_log(float3 v) {
    return float3(
        vf_linear_to_apple_log_1(v.x),
        vf_linear_to_apple_log_1(v.y),
        vf_linear_to_apple_log_1(v.z)
    );
}

static inline float vf_hlg_to_scene_linear_1(float v) {
    float p = clamp(v, 0.0f, 1.0f);
    if (p <= 0.5f) {
        return (p * p) / 3.0f;
    }
    return (exp((p - vf_hlg_c) / vf_hlg_a) + vf_hlg_b) / 12.0f;
}

static inline float3 vf_hlg_to_scene_linear(float3 v) {
    return float3(
        vf_hlg_to_scene_linear_1(v.x),
        vf_hlg_to_scene_linear_1(v.y),
        vf_hlg_to_scene_linear_1(v.z)
    );
}

static inline float vf_scene_linear_to_hlg_1(float x) {
    float e = clamp(x, 0.0f, 1.0f);
    if (e <= (1.0f / 12.0f)) {
        return sqrt(max(3.0f * e, 0.0f));
    }
    return vf_hlg_a * log(max(12.0f * e - vf_hlg_b, 1e-10f)) + vf_hlg_c;
}

static inline float3 vf_scene_linear_to_hlg(float3 v) {
    return float3(
        vf_scene_linear_to_hlg_1(v.x),
        vf_scene_linear_to_hlg_1(v.y),
        vf_scene_linear_to_hlg_1(v.z)
    );
}

static inline float vf_pq_to_linear_1(float v) {
    float p = clamp(v, 0.0f, 1.0f);
    float vp = vf_pow_pos(p, 1.0f / vf_pq_m2);
    float num = max(vp - vf_pq_c1, 0.0f);
    float den = max(vf_pq_c2 - vf_pq_c3 * vp, 1e-6f);
    return vf_pow_pos(num / den, 1.0f / vf_pq_m1);
}

static inline float3 vf_pq_to_linear(float3 v) {
    return float3(vf_pq_to_linear_1(v.x), vf_pq_to_linear_1(v.y), vf_pq_to_linear_1(v.z));
}

static inline float vf_linear_to_pq_1(float l) {
    float y = clamp(l, 0.0f, 1.0f);
    float ym = vf_pow_pos(y, vf_pq_m1);
    return vf_pow_pos((vf_pq_c1 + vf_pq_c2 * ym) / (1.0f + vf_pq_c3 * ym), vf_pq_m2);
}

static inline float3 vf_linear_to_pq(float3 v) {
    return float3(vf_linear_to_pq_1(v.x), vf_linear_to_pq_1(v.y), vf_linear_to_pq_1(v.z));
}

static inline float vf_linear_to_rec709_1(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    return v < 0.018f ? (4.5f * v) : (1.099f * vf_pow_pos(v, 0.45f) - 0.099f);
}

static inline float3 vf_linear_to_rec709(float3 v) {
    return float3(
        vf_linear_to_rec709_1(v.x),
        vf_linear_to_rec709_1(v.y),
        vf_linear_to_rec709_1(v.z)
    );
}

static inline float vf_rec709_to_linear_1(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    return v < 0.081f ? (v / 4.5f) : vf_pow_pos((v + 0.099f) / 1.099f, 1.0f / 0.45f);
}

static inline float3 vf_rec709_to_linear(float3 v) {
    return float3(
        vf_rec709_to_linear_1(v.x),
        vf_rec709_to_linear_1(v.y),
        vf_rec709_to_linear_1(v.z)
    );
}

static inline float vf_linear_to_srgb_1(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    return v <= 0.0031308f ? (12.92f * v) : (1.055f * vf_pow_pos(v, 1.0f / 2.4f) - 0.055f);
}

static inline float3 vf_linear_to_srgb(float3 v) {
    return float3(
        vf_linear_to_srgb_1(v.x),
        vf_linear_to_srgb_1(v.y),
        vf_linear_to_srgb_1(v.z)
    );
}

static inline float vf_srgb_to_linear_1(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    return v <= 0.04045f ? (v / 12.92f) : vf_pow_pos((v + 0.055f) / 1.055f, 2.4f);
}

static inline float3 vf_srgb_to_linear(float3 v) {
    return float3(
        vf_srgb_to_linear_1(v.x),
        vf_srgb_to_linear_1(v.y),
        vf_srgb_to_linear_1(v.z)
    );
}

// Apple Rec.709 tone curve (from v1 Look.swift).
static inline float vf_apple_tone(float x) {
    float xp = max(x, 0.0f);
    float num = xp * (3.53968f * xp + 0.14854f);
    float den = xp * (3.36558f * xp + 1.34773f) + 0.13676f;
    return min(num / max(den, 1e-6f), 1.0f);
}

// Luminance-preserving highlight desaturation toward white when any channel exceeds 1.0.
static inline float3 vf_desat_highlights(float3 o) {
    float m = vf_max3(o);
    if (m > 1.0f) {
        float l = clamp(dot(o, vf_luma709), 0.0f, 1.0f);
        float k = clamp((1.0f - l) / max(m - l, 1e-6f), 0.0f, 1.0f);
        o = float3(l) + (o - float3(l)) * k;
    }
    return o;
}

static inline float3 vf_apply_apple_rec709_linear(float3 lin709) {
    float n = max(mix(vf_max3(lin709), dot(lin709, vf_luma709), 0.426f), 1e-6f);
    float3 o = lin709 * (vf_apple_tone(n) / n);
    float l = dot(o, vf_luma709);
    o = float3(l) + (o - float3(l)) * 1.068f;
    return clamp(vf_desat_highlights(o), float3(0.0f), float3(1.0f));
}

static inline float3 vf_apply_agx(float3 linearBT709, bool punchy) {
    const float minEv = -12.47393f;
    const float maxEv = 4.026069f;
    float3 c = vf_mul3x3_rows(vf_agx_inset_r0, vf_agx_inset_r1, vf_agx_inset_r2, max(linearBT709, float3(0.0f)));
    c = max(c, float3(1e-10f));
    c = log2(c);
    c = clamp((c - minEv) / (maxEv - minEv), float3(0.0f), float3(1.0f));
    float3 x2 = c * c;
    float3 x4 = x2 * x2;
    c = 15.5f * x4 * x2 - 40.14f * x4 * c + 31.96f * x4 - 6.868f * x2 * c + 0.4298f * x2 + 0.1191f * c - 0.00232f;
    c = vf_mul3x3_rows(vf_agx_outset_r0, vf_agx_outset_r1, vf_agx_outset_r2, c);
    c = vf_pow3_pos(max(c, float3(0.0f)), 2.2f);
    if (punchy) {
        c = vf_pow3_pos(max(c, float3(0.0f)), 1.25f);
        float luma = dot(c, vf_luma709);
        c = float3(luma) + 1.2f * (c - float3(luma));
    }
    return clamp(c, float3(0.0f), float3(1.0f));
}

static inline float3 vf_decode_rec709_look(float3 encoded, uint space, bool isSRGBTransfer) {
    switch (space) {
        case 0u: { // Apple Log (BT.2020)
            float3 lin = vf_mul3x3_rows(vf_bt2020_to_709_r0, vf_bt2020_to_709_r1, vf_bt2020_to_709_r2,
                                        vf_apple_log_to_linear(encoded));
            return vf_linear_to_rec709(vf_apply_apple_rec709_linear(lin));
        }
        case 1u: { // Apple Log 2 (Apple Wide Gamut)
            float3 lin = vf_mul3x3_rows(vf_awg_to_709_r0, vf_awg_to_709_r1, vf_awg_to_709_r2,
                                        vf_apple_log_to_linear(encoded));
            return vf_linear_to_rec709(vf_apply_apple_rec709_linear(lin));
        }
        case 2u: { // HLG BT.2020 — exact 6e7ec2f inverse OETF + inverse OOTF (no /0.265 lift)
            float3 e = vf_hlg_to_scene_linear(encoded);
            float ys = max(dot(e, vf_luma2020), 1e-4f);
            float3 scaled = e * pow(ys, (1.0f / 1.2f) - 1.0f);
            float3 o = vf_mul3x3_rows(vf_bt2020_to_709_r0, vf_bt2020_to_709_r1, vf_bt2020_to_709_r2, scaled);
            o = clamp(vf_desat_highlights(o), float3(0.0f), float3(1.0f));
            return vf_linear_to_rec709(o);
        }
        case 3u: { // PQ BT.2020 (203 nits diffuse white)
            float3 lin2020 = vf_pq_to_linear(encoded) * (10000.0f / 203.0f);
            float3 lin = vf_mul3x3_rows(vf_bt2020_to_709_r0, vf_bt2020_to_709_r1, vf_bt2020_to_709_r2, lin2020);
            return vf_linear_to_rec709(vf_apply_apple_rec709_linear(lin));
        }
        case 4u: { // P3-D65 (unified to Rec.709 OETF to match CAMetalLayer itur_709 colorspace)
            float3 srcLin = isSRGBTransfer ? vf_srgb_to_linear(encoded) : vf_rec709_to_linear(encoded);
            float3 lin = vf_mul3x3_rows(vf_p3_to_709_r0, vf_p3_to_709_r1, vf_p3_to_709_r2, srcLin);
            return vf_linear_to_rec709(clamp(vf_desat_highlights(lin), float3(0.0f), float3(1.0f)));
        }
        case 6u: { // Linear BT.709
            return vf_linear_to_rec709(clamp(vf_desat_highlights(encoded), float3(0.0f), float3(1.0f)));
        }
        default: // 5 = Rec.709
            return isSRGBTransfer
                ? vf_linear_to_rec709(vf_srgb_to_linear(encoded))
                : clamp(encoded, float3(0.0f), float3(1.0f));
    }
}

static inline float3 vf_decode_scene_linear_709(float3 encoded, uint space, bool isSRGBTransfer) {
    switch (space) {
        case 0u:
            return vf_mul3x3_rows(vf_bt2020_to_709_r0, vf_bt2020_to_709_r1, vf_bt2020_to_709_r2,
                                  vf_apple_log_to_linear(encoded));
        case 1u:
            return vf_mul3x3_rows(vf_awg_to_709_r0, vf_awg_to_709_r1, vf_awg_to_709_r2,
                                  vf_apple_log_to_linear(encoded));
        case 2u: {
            float3 e = vf_hlg_to_scene_linear(encoded) * 2.5f;
            return vf_mul3x3_rows(vf_bt2020_to_709_r0, vf_bt2020_to_709_r1, vf_bt2020_to_709_r2, e);
        }
        case 3u: {
            float3 lin2020 = vf_pq_to_linear(encoded) * (10000.0f / 203.0f);
            return vf_mul3x3_rows(vf_bt2020_to_709_r0, vf_bt2020_to_709_r1, vf_bt2020_to_709_r2, lin2020);
        }
        case 4u:
            return vf_mul3x3_rows(vf_p3_to_709_r0, vf_p3_to_709_r1, vf_p3_to_709_r2,
                                  isSRGBTransfer ? vf_srgb_to_linear(encoded) : vf_rec709_to_linear(encoded));
        case 6u:
            return max(encoded, float3(0.0f));
        default: // 5 = Rec.709
            return isSRGBTransfer ? vf_srgb_to_linear(encoded) : vf_rec709_to_linear(encoded);
    }
}

static inline float3 vf_decode_to_display(float3 encoded,
                                          uint space,
                                          uint look,
                                          uint lutKind,
                                          uint lutSize,
                                          bool isSRGBTransfer,
                                          float3 domainMin,
                                          float3 domainMax,
                                          texture3d<half> lut3D,
                                          texture2d<half> lut1D) {
    if (look == 3u) { // Raw
        return clamp(encoded, float3(0.0f), float3(1.0f));
    }
    if (look == 1u || look == 2u) { // AgX / AgX Punchy (Rec.709 OETF matches ColorPipeline.metal & itur_709 layer)
        float3 lin709 = vf_decode_scene_linear_709(encoded, space, isSRGBTransfer);
        return vf_linear_to_rec709(vf_apply_agx(lin709, look == 2u));
    }
    if (look == 4u) { // Custom .cube LUT
        float3 span = max(domainMax - domainMin, float3(1e-6f));
        float3 t = clamp((encoded - domainMin) / span, float3(0.0f), float3(1.0f));
        if (lutKind == 1u && !is_null_texture(lut1D)) {
            uint rawN = lutSize > 0u ? lutSize : lut1D.get_width();
            float n = float(max(rawN, 2u));
            float scale = (n - 1.0f) / n;
            float bias = 0.5f / n;
            float r = float(lut1D.sample(vf_linear_sampler, float2(t.x * scale + bias, 0.5f)).r);
            float g = float(lut1D.sample(vf_linear_sampler, float2(t.y * scale + bias, 0.5f)).g);
            float b = float(lut1D.sample(vf_linear_sampler, float2(t.z * scale + bias, 0.5f)).b);
            return clamp(float3(r, g, b), float3(0.0f), float3(1.0f));
        }
        if (lutKind == 2u && !is_null_texture(lut3D)) {
            uint rawN = lutSize > 0u ? lutSize : lut3D.get_width();
            float n = float(max(rawN, 2u));
            float3 uvw = (t * (n - 1.0f) + 0.5f) / n;
            float3 sampled = float3(lut3D.sample(vf_linear_sampler, uvw).rgb);
            return clamp(sampled, float3(0.0f), float3(1.0f));
        }
    }
    return vf_decode_rec709_look(encoded, space, isSRGBTransfer);
}

// MARK: - Vertex Entry Points

vertex vf_VertexOut vf_vertex(uint vid [[vertex_id]], constant vf_Uniforms &u [[buffer(0)]]) {
    float2 q = float2(float(vid & 1u), float((vid >> 1u) & 1u));
    float2 ndc = (q * 2.0f - 1.0f) * u.quadScale.xy + u.quadScale.zw;
    vf_VertexOut out;
    out.position = float4(ndc, 0.0f, 1.0f);
    out.uv = float2(q.x, 1.0f - q.y);
    return out;
}

vertex vf_VertexOut vf_fullscreen_vertex(uint vid [[vertex_id]]) {
    float2 q = float2(float(vid & 1u), float((vid >> 1u) & 1u));
    vf_VertexOut out;
    out.position = float4(q * 2.0f - 1.0f, 0.0f, 1.0f);
    out.uv = float2(q.x, 1.0f - q.y);
    return out;
}

// ============================================================================
// MARK: - Procedural VFX-Studio / Architectural Loft Scene (vf_sim_fragment)
// ============================================================================

constant uint vf_mat_wall        = 0u;
constant uint vf_mat_floor       = 1u;
constant uint vf_mat_ceiling     = 2u;
constant uint vf_mat_window_left = 3u;
constant uint vf_mat_window_back = 4u;
constant uint vf_mat_reveal      = 5u;
constant uint vf_mat_sill        = 6u;
constant uint vf_mat_oak         = 7u;
constant uint vf_mat_pedestal    = 8u;
constant uint vf_mat_black_metal = 9u;
constant uint vf_mat_chrome      = 10u;
constant uint vf_mat_grey_ball   = 11u;
constant uint vf_mat_checker     = 12u;
constant uint vf_mat_lamp_disc   = 13u;
constant uint vf_mat_lamp_body   = 14u;
constant uint vf_mat_snoot       = 15u;
constant uint vf_mat_column      = 16u;
constant uint vf_mat_acoustic    = 17u;
constant uint vf_mat_door        = 18u;
constant uint vf_mat_tube_light  = 19u;
constant uint vf_mat_rear_art    = 20u;
constant uint vf_mat_dark_gap    = 21u;

// Room dimensions (metres, Y-up).
constant float3 vf_room_min = float3(-3.40f, 0.00f, -3.60f);
constant float3 vf_room_max = float3( 3.40f, 3.60f,  3.80f);

// Left-wall industrial window (x = -3.40, recessed to -3.62).
constant float vf_lwin_z0 = -2.55f;
constant float vf_lwin_z1 =  0.95f;
constant float vf_lwin_y0 =  0.55f;
constant float vf_lwin_y1 =  3.15f;

// Back-left-wall industrial window (z = -3.60, recessed to -3.82).
constant float vf_bwin_x0 = -2.55f;
constant float vf_bwin_x1 = -0.75f;
constant float vf_bwin_y0 =  0.65f;
constant float vf_bwin_y1 =  3.15f;

// Rear-wall recessed doorway (z = +3.80, recessed to +3.94).
constant float vf_door_x0 = 0.55f;
constant float vf_door_x1 = 1.65f;
constant float vf_door_y1 = 2.38f;

// VFX supervisor's trio on the y = 0.78 plinth.
constant float3 vf_chrome_pos = float3(-0.22f, 1.045f, -0.56f);
constant float3 vf_grey_pos   = float3( 0.18f, 1.045f, -0.58f);
constant float  vf_sphere_r   = 0.125f;

// 24-patch ColorChecker OBB (tilted back 26 deg around X, yawed +2.5 deg around Y).
constant float3 vf_cc_center = float3(-0.01f, 0.8615f, -0.35f);
constant float3 vf_cc_he     = float3(0.132f, 0.088f, 0.0045f);
constant float3 vf_cc_ax     = float3( 0.99904822f, 0.0f,        -0.04361939f);
constant float3 vf_cc_ay     = float3(-0.01912148f, 0.89879405f, -0.43795392f);
constant float3 vf_cc_az     = float3( 0.03920485f, 0.43837115f,  0.89793860f);

// Key light unit vectors (pre-normalized compile-time literals).
// Direction toward angled 6500K daylight outside the left-wall window: normalize(-0.82, 0.36, 0.40).
constant float3 vf_sun_dir      = float3(-0.83603858f, 0.36704132f, 0.40782369f);
// Bright overcast cloud-break direction visible through the back-left window: normalize(-0.36, 0.26, -0.89).
constant float3 vf_sky_glow_dir = float3(-0.36194159f, 0.26140227f, -0.89480005f);
// Warm 3000K cinema Fresnel/softbox practical lamp on right C-stand.
constant float3 vf_lamp_pos     = float3(1.08f, 1.54f, -0.94f);
constant float3 vf_lamp_dir     = float3(-0.82522700f, -0.43511968f, 0.36009904f);

// Classic 24-patch Macbeth ColorChecker linear sRGB/BT.709 reflectances (6 cols x 4 rows, top-to-bottom).
constant float3 vf_macbeth[24] = {
    // Row 0: Natural
    float3(0.1714f, 0.0844f, 0.0578f), // Dark skin
    float3(0.5395f, 0.3050f, 0.2232f), // Light skin
    float3(0.1221f, 0.1946f, 0.3372f), // Blue sky
    float3(0.0953f, 0.1499f, 0.0561f), // Foliage
    float3(0.2346f, 0.2159f, 0.4397f), // Blue flower
    float3(0.1356f, 0.5089f, 0.4020f), // Bluish green
    // Row 1: Miscellaneous
    float3(0.6724f, 0.2086f, 0.0252f), // Orange
    float3(0.0802f, 0.1046f, 0.3813f), // Purplish blue
    float3(0.5333f, 0.1022f, 0.1248f), // Moderate red
    float3(0.1119f, 0.0452f, 0.1499f), // Purple
    float3(0.3372f, 0.5029f, 0.0513f), // Yellow green
    float3(0.7454f, 0.3663f, 0.0273f), // Orange yellow
    // Row 2: Primary & secondary
    float3(0.0395f, 0.0467f, 0.3050f), // Blue
    float3(0.0612f, 0.2961f, 0.0666f), // Green
    float3(0.4287f, 0.0369f, 0.0452f), // Red
    float3(0.7991f, 0.5711f, 0.0137f), // Yellow
    float3(0.4969f, 0.0931f, 0.3005f), // Magenta
    float3(0.0024f, 0.2346f, 0.3564f), // Cyan
    // Row 3: Neutral grayscale ramp (white -> black)
    float3(0.8963f, 0.8963f, 0.8879f), // White 9.5
    float3(0.5776f, 0.5776f, 0.5776f), // Neutral 8
    float3(0.3515f, 0.3515f, 0.3515f), // Neutral 6.5
    float3(0.1946f, 0.1946f, 0.1912f), // Neutral 5
    float3(0.0908f, 0.0908f, 0.0908f), // Neutral 3.5
    float3(0.0343f, 0.0343f, 0.0343f)  // Black 2
};

struct vf_Hit {
    float t;
    float3 p;
    float3 n;
    uint mat;
    float2 uv; // Material-local coordinate (ColorChecker XY, lamp disc radius, etc.)
    float aux; // Extra scalar (e.g. ColorChecker front-face flag, snoot inner flag)
};

// Sine-free 2D hash & smooth value noise (consistent across Apple GPU & Simulator).
static inline float vf_hash21(float2 p) {
    float3 p3 = fract(float3(p.x, p.y, p.x) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float vf_vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = vf_hash21(i);
    float b = vf_hash21(i + float2(1.0f, 0.0f));
    float c = vf_hash21(i + float2(0.0f, 1.0f));
    float d = vf_hash21(i + float2(1.0f, 1.0f));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float vf_fbm3(float2 p) {
    float v = 0.0f;
    float a = 0.52f;
    for (int i = 0; i < 3; ++i) {
        v += a * vf_vnoise(p);
        p = float2(0.8f * p.x - 0.6f * p.y, 0.6f * p.x + 0.8f * p.y) * 2.07f + float2(13.1f, 7.7f);
        a *= 0.48f;
    }
    return v;
}

// MARK: - Analytical Ray Intersectors

static inline bool vf_aabb_overlaps(float3 ro, float3 invRd, float3 bmin, float3 bmax, float tMax) {
    float3 t0 = (bmin - ro) * invRd;
    float3 t1 = (bmax - ro) * invRd;
    float3 tsm = min(t0, t1);
    float3 tbg = max(t0, t1);
    float tN = max(tsm.x, max(tsm.y, tsm.z));
    float tF = min(tbg.x, min(tbg.y, tbg.z));
    return (tF >= max(tN, 0.0f)) && (tN < tMax);
}

static inline bool vf_hit_aabb(float3 ro, float3 invRd, float3 bmin, float3 bmax,
                               float tMin, float tMax,
                               thread float &outT, thread float3 &outN) {
    float3 t0 = (bmin - ro) * invRd;
    float3 t1 = (bmax - ro) * invRd;
    float3 tsm = min(t0, t1);
    float3 tbg = max(t0, t1);
    float tN = max(tsm.x, max(tsm.y, tsm.z));
    float tF = min(tbg.x, min(tbg.y, tbg.z));
    if (tN > tF || tN < tMin || tN >= tMax) {
        return false;
    }
    outT = tN;
    if (tsm.x >= tsm.y && tsm.x >= tsm.z) {
        outN = float3(invRd.x > 0.0f ? -1.0f : 1.0f, 0.0f, 0.0f);
    } else if (tsm.y >= tsm.z) {
        outN = float3(0.0f, invRd.y > 0.0f ? -1.0f : 1.0f, 0.0f);
    } else {
        outN = float3(0.0f, 0.0f, invRd.z > 0.0f ? -1.0f : 1.0f);
    }
    return true;
}

static inline bool vf_hit_sphere(float3 ro, float3 rd, float3 c, float r,
                                 float tMin, float tMax,
                                 thread float &outT, thread float3 &outN) {
    float3 oc = ro - c;
    float b = dot(oc, rd);
    float c2 = dot(oc, oc) - r * r;
    float h = b * b - c2;
    if (h < 0.0f) {
        return false;
    }
    float t = -b - sqrt(max(h, 0.0f));
    if (t < tMin || t >= tMax) {
        return false;
    }
    outT = t;
    outN = (oc + rd * t) / r;
    return true;
}

static inline bool vf_hit_vcyl(float3 ro, float3 rd, float2 cxz, float y0, float y1, float r,
                               float tMin, float tMax,
                               thread float &outT, thread float3 &outN) {
    bool hit = false;
    float best = tMax;
    float3 bestN = float3(0.0f, 1.0f, 0.0f);
    float2 oc = ro.xz - cxz;
    float a = dot(rd.xz, rd.xz);
    if (a > 1e-10f) {
        float b = dot(oc, rd.xz);
        float c = dot(oc, oc) - r * r;
        float h = b * b - a * c;
        if (h >= 0.0f) {
            float t = (-b - sqrt(max(h, 0.0f))) / a;
            if (t >= tMin && t < best) {
                float y = ro.y + rd.y * t;
                if (y >= y0 && y <= y1) {
                    best = t;
                    float2 n2 = (oc + rd.xz * t) / r;
                    bestN = float3(n2.x, 0.0f, n2.y);
                    hit = true;
                }
            }
        }
    }
    if (abs(rd.y) > 1e-7f) {
        float yc = rd.y < 0.0f ? y1 : y0;
        float t = (yc - ro.y) / rd.y;
        if (t >= tMin && t < best) {
            float2 d = (ro.xz + rd.xz * t) - cxz;
            if (dot(d, d) <= r * r) {
                best = t;
                bestN = float3(0.0f, rd.y < 0.0f ? 1.0f : -1.0f, 0.0f);
                hit = true;
            }
        }
    }
    if (hit) {
        outT = best;
        outN = bestN;
    }
    return hit;
}

static inline bool vf_hit_cyl(float3 ro, float3 rd, float3 pa, float3 pb, float ra, bool capped,
                              float tMin, float tMax,
                              thread float &outT, thread float3 &outN, thread float &outInner) {
    float3 ba = pb - pa;
    float3 oc = ro - pa;
    float baba = dot(ba, ba);
    if (baba < 1e-10f) {
        return false;
    }
    float bard = dot(ba, rd);
    float baoc = dot(ba, oc);
    float k2 = baba - bard * bard;
    float k1 = baba * dot(oc, rd) - baoc * bard;
    float k0 = baba * dot(oc, oc) - baoc * baoc - ra * ra * baba;
    bool hit = false;
    float best = tMax;
    float3 bestN = float3(0.0f, 1.0f, 0.0f);
    float inner = 0.0f;

    if (k2 > 1e-10f) {
        float h = k1 * k1 - k2 * k0;
        if (h >= 0.0f) {
            float sh = sqrt(max(h, 0.0f));
            float t0 = (-k1 - sh) / k2;
            float y0 = baoc + t0 * bard;
            if (t0 >= tMin && t0 < best && y0 >= 0.0f && y0 <= baba) {
                best = t0;
                bestN = vf_safe_norm(oc + t0 * rd - ba * (y0 / baba), float3(0.0f, 1.0f, 0.0f));
                inner = 0.0f;
                hit = true;
            } else if (!capped) {
                float t1 = (-k1 + sh) / k2;
                float y1 = baoc + t1 * bard;
                if (t1 >= tMin && t1 < best && y1 >= 0.0f && y1 <= baba) {
                    best = t1;
                    bestN = -vf_safe_norm(oc + t1 * rd - ba * (y1 / baba), float3(0.0f, 1.0f, 0.0f));
                    inner = 1.0f;
                    hit = true;
                }
            }
        }
    }
    if (capped && abs(bard) > 1e-8f) {
        float tCap = ((bard > 0.0f ? 0.0f : baba) - baoc) / bard;
        if (tCap >= tMin && tCap < best) {
            float3 q = oc + rd * tCap - (bard > 0.0f ? float3(0.0f) : ba);
            if (dot(q, q) <= ra * ra) {
                best = tCap;
                bestN = (bard > 0.0f ? -ba : ba) * rsqrt(baba);
                inner = 0.0f;
                hit = true;
            }
        }
    }
    if (hit) {
        outT = best;
        outN = bestN;
        outInner = inner;
    }
    return hit;
}

static inline bool vf_hit_disk(float3 ro, float3 rd, float3 c, float3 n, float r,
                               float tMin, float tMax,
                               thread float &outT, thread float &outRadFrac) {
    float denom = dot(rd, n);
    if (denom >= -1e-6f) {
        return false;
    }
    float t = dot(c - ro, n) / denom;
    if (t < tMin || t >= tMax) {
        return false;
    }
    float3 d = (ro + rd * t) - c;
    float d2 = dot(d, d);
    if (d2 > r * r) {
        return false;
    }
    outT = t;
    outRadFrac = sqrt(max(d2, 0.0f)) / r;
    return true;
}

static inline float3 vf_bevel_box_normal(float3 p, float3 n, float3 c, float3 he, float bev, float strength) {
    float3 lp = p - c;
    float3 dEdge = max(abs(lp) - (he - bev), float3(0.0f));
    if (dot(dEdge, dEdge) > 1e-10f) {
        float3 sgn = select(float3(-1.0f), float3(1.0f), lp >= float3(0.0f));
        float3 bn = vf_safe_norm(dEdge * sgn, n);
        return vf_safe_norm(mix(n, bn, strength), n);
    }
    return n;
}

// MARK: - Scene Trace (Analytical, Non-Recursive)

static inline vf_Hit vf_sim_trace(float3 ro, float3 rd) {
    float3 invRd = vf_safe_inv_dir(rd);
    const float tMin = 0.002f;

    vf_Hit hit;
    hit.t = 20.0f;
    hit.p = ro + rd * 20.0f;
    hit.n = float3(0.0f, 1.0f, 0.0f);
    hit.mat = vf_mat_wall;
    hit.uv = float2(0.0f);
    hit.aux = 0.0f;

    // 1. Interior room shell (exit slab of vf_room_min..vf_room_max).
    {
        float3 t0 = (vf_room_min - ro) * invRd;
        float3 t1 = (vf_room_max - ro) * invRd;
        float3 tbg = max(t0, t1);
        float tRoom = min(tbg.x, min(tbg.y, tbg.z));
        if (tRoom > tMin && tRoom < hit.t) {
            float3 rp = ro + rd * tRoom;
            hit.t = tRoom;
            hit.p = rp;
            if (tbg.x <= tbg.y && tbg.x <= tbg.z) {
                hit.n = float3(invRd.x > 0.0f ? -1.0f : 1.0f, 0.0f, 0.0f);
                hit.mat = vf_mat_wall;
                // Left-wall recessed industrial window (0.22 m deep reveal).
                if (hit.n.x > 0.5f && rp.z >= vf_lwin_z0 && rp.z <= vf_lwin_z1 &&
                    rp.y >= vf_lwin_y0 && rp.y <= vf_lwin_y1) {
                    float tx = (-3.62f - rp.x) * invRd.x;
                    float ty = ((rd.y >= 0.0f ? vf_lwin_y1 : vf_lwin_y0) - rp.y) * invRd.y;
                    float tz = ((rd.z >= 0.0f ? vf_lwin_z1 : vf_lwin_z0) - rp.z) * invRd.z;
                    float dt = max(min(tx, min(ty, tz)), 0.0f);
                    hit.t = tRoom + dt;
                    hit.p = rp + rd * dt;
                    if (tx <= ty && tx <= tz) {
                        hit.n = float3(1.0f, 0.0f, 0.0f);
                        hit.mat = vf_mat_window_left;
                    } else if (ty <= tz) {
                        hit.n = float3(0.0f, rd.y >= 0.0f ? -1.0f : 1.0f, 0.0f);
                        hit.mat = rd.y < 0.0f ? vf_mat_sill : vf_mat_reveal;
                        hit.aux = clamp((-3.40f - hit.p.x) / 0.22f, 0.0f, 1.0f);
                    } else {
                        hit.n = float3(0.0f, 0.0f, rd.z >= 0.0f ? -1.0f : 1.0f);
                        hit.mat = vf_mat_reveal;
                        hit.aux = clamp((-3.40f - hit.p.x) / 0.22f, 0.0f, 1.0f);
                    }
                }
            } else if (tbg.y <= tbg.z) {
                hit.n = float3(0.0f, invRd.y > 0.0f ? -1.0f : 1.0f, 0.0f);
                hit.mat = invRd.y > 0.0f ? vf_mat_ceiling : vf_mat_floor;
            } else {
                hit.n = float3(0.0f, 0.0f, invRd.z > 0.0f ? -1.0f : 1.0f);
                hit.mat = vf_mat_wall;
                // Back-left-wall recessed industrial window (0.22 m deep reveal).
                if (hit.n.z > 0.5f && rp.x >= vf_bwin_x0 && rp.x <= vf_bwin_x1 &&
                    rp.y >= vf_bwin_y0 && rp.y <= vf_bwin_y1) {
                    float tz = (-3.82f - rp.z) * invRd.z;
                    float ty = ((rd.y >= 0.0f ? vf_bwin_y1 : vf_bwin_y0) - rp.y) * invRd.y;
                    float tx = ((rd.x >= 0.0f ? vf_bwin_x1 : vf_bwin_x0) - rp.x) * invRd.x;
                    float dt = max(min(tz, min(ty, tx)), 0.0f);
                    hit.t = tRoom + dt;
                    hit.p = rp + rd * dt;
                    if (tz <= ty && tz <= tx) {
                        hit.n = float3(0.0f, 0.0f, 1.0f);
                        hit.mat = vf_mat_window_back;
                    } else if (ty <= tx) {
                        hit.n = float3(0.0f, rd.y >= 0.0f ? -1.0f : 1.0f, 0.0f);
                        hit.mat = rd.y < 0.0f ? vf_mat_sill : vf_mat_reveal;
                        hit.aux = clamp((-3.60f - hit.p.z) / 0.22f, 0.0f, 1.0f);
                    } else {
                        hit.n = float3(rd.x >= 0.0f ? -1.0f : 1.0f, 0.0f, 0.0f);
                        hit.mat = vf_mat_reveal;
                        hit.aux = clamp((-3.60f - hit.p.z) / 0.22f, 0.0f, 1.0f);
                    }
                } else if (hit.n.z < -0.5f && rp.x >= vf_door_x0 && rp.x <= vf_door_x1 &&
                           rp.y <= vf_door_y1) {
                    // Rear-wall recessed architectural doorway (0.14 m deep).
                    float tz = (3.94f - rp.z) * invRd.z;
                    float ty = ((rd.y >= 0.0f ? vf_door_y1 : 0.0f) - rp.y) * invRd.y;
                    float tx = ((rd.x >= 0.0f ? vf_door_x1 : vf_door_x0) - rp.x) * invRd.x;
                    float dt = max(min(tz, min(ty, tx)), 0.0f);
                    hit.t = tRoom + dt;
                    hit.p = rp + rd * dt;
                    if (tz <= ty && tz <= tx) {
                        hit.n = float3(0.0f, 0.0f, -1.0f);
                        hit.mat = vf_mat_door;
                    } else if (ty <= tx) {
                        hit.n = float3(0.0f, rd.y >= 0.0f ? -1.0f : 1.0f, 0.0f);
                        hit.mat = rd.y < 0.0f ? vf_mat_floor : vf_mat_black_metal;
                    } else {
                        hit.n = float3(rd.x >= 0.0f ? -1.0f : 1.0f, 0.0f, 0.0f);
                        hit.mat = vf_mat_black_metal;
                    }
                }
            }
        }
    }

    float t = 0.0f;
    float3 n = float3(0.0f, 1.0f, 0.0f);
    float inner = 0.0f;

    // 2. Foreground plinth + VFX supervisor's trio (guarded by single coarse AABB).
    if (vf_aabb_overlaps(ro, invRd, float3(-0.68f, 0.0f, -0.90f), float3(0.68f, 1.19f, -0.20f), hit.t)) {
        // Smoked-oak plank tabletop (1.32 x 0.055 x 0.66 m, top at y = 0.78).
        if (vf_hit_aabb(ro, invRd, float3(-0.66f, 0.725f, -0.88f), float3(0.66f, 0.78f, -0.22f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t;
            hit.n = vf_bevel_box_normal(hit.p, n, float3(0.0f, 0.7525f, -0.55f), float3(0.66f, 0.0275f, 0.33f), 0.006f, 0.72f);
            hit.mat = vf_mat_oak;
        }
        // Shadow-gap collar beneath tabletop.
        if (vf_hit_aabb(ro, invRd, float3(-0.50f, 0.695f, -0.76f), float3(0.50f, 0.725f, -0.34f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_dark_gap;
        }
        // Recessed honed-charcoal concrete pedestal.
        if (vf_hit_aabb(ro, invRd, float3(-0.54f, 0.05f, -0.79f), float3(0.54f, 0.695f, -0.31f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t;
            hit.n = vf_bevel_box_normal(hit.p, n, float3(0.0f, 0.3725f, -0.55f), float3(0.54f, 0.3225f, 0.24f), 0.005f, 0.60f);
            hit.mat = vf_mat_pedestal;
        }
        // Recessed toe-kick.
        if (vf_hit_aabb(ro, invRd, float3(-0.48f, 0.0f, -0.74f), float3(0.48f, 0.05f, -0.36f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_dark_gap;
        }
        // Mirror-chrome sphere + pin + base puck.
        if (vf_hit_sphere(ro, rd, vf_chrome_pos, vf_sphere_r, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_chrome;
        }
        if (vf_hit_vcyl(ro, rd, vf_chrome_pos.xz, 0.795f, 0.928f, 0.0085f, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        if (vf_hit_vcyl(ro, rd, vf_chrome_pos.xz, 0.78f, 0.796f, 0.044f, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        // Matte 18% neutral grey sphere + pin + base puck.
        if (vf_hit_sphere(ro, rd, vf_grey_pos, vf_sphere_r, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_grey_ball;
        }
        if (vf_hit_vcyl(ro, rd, vf_grey_pos.xz, 0.795f, 0.928f, 0.0085f, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        if (vf_hit_vcyl(ro, rd, vf_grey_pos.xz, 0.78f, 0.796f, 0.044f, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        // 24-patch ColorChecker OBB.
        {
            float3 d = ro - vf_cc_center;
            float3 lro = float3(dot(d, vf_cc_ax), dot(d, vf_cc_ay), dot(d, vf_cc_az));
            float3 lrd = float3(dot(rd, vf_cc_ax), dot(rd, vf_cc_ay), dot(rd, vf_cc_az));
            float3 lInv = vf_safe_inv_dir(lrd);
            float3 ln = float3(0.0f, 0.0f, 1.0f);
            if (vf_hit_aabb(lro, lInv, -vf_cc_he, vf_cc_he, tMin, hit.t, t, ln)) {
                float3 lp = lro + lrd * t;
                hit.t = t;
                hit.p = ro + rd * t;
                hit.n = vf_cc_ax * ln.x + vf_cc_ay * ln.y + vf_cc_az * ln.z;
                hit.mat = vf_mat_checker;
                hit.uv = lp.xy;
                hit.aux = ln.z > 0.5f ? 1.0f : 0.0f;
            }
        }
        // Tiny matte-black easel strut behind ColorChecker.
        if (vf_hit_cyl(ro, rd, float3(-0.01f, 0.875f, -0.362f), float3(-0.01f, 0.780f, -0.445f),
                       0.007f, true, tMin, hit.t, t, n, inner)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
    }

    // 3. Warm 3000K cinema Fresnel/softbox lamp & matte-black C-stand (coarse AABB).
    if (vf_aabb_overlaps(ro, invRd, float3(0.80f, 0.0f, -1.58f), float3(1.74f, 1.86f, -0.68f), hit.t)) {
        // Cylindrical matte-black lamp housing.
        if (vf_hit_cyl(ro, rd, vf_lamp_pos - vf_lamp_dir * 0.22f, vf_lamp_pos, 0.135f, true,
                       tMin, hit.t, t, n, inner)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_lamp_body;
        }
        // Hollow barn-door / snoot rim.
        if (vf_hit_cyl(ro, rd, vf_lamp_pos - vf_lamp_dir * 0.01f, vf_lamp_pos + vf_lamp_dir * 0.068f,
                       0.162f, false, tMin, hit.t, t, n, inner)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_snoot; hit.aux = inner;
        }
        // Glowing warm 3000K diffuser disc.
        float radFrac = 0.0f;
        if (vf_hit_disk(ro, rd, vf_lamp_pos + vf_lamp_dir * 0.003f, vf_lamp_dir, 0.128f,
                        tMin, hit.t, t, radFrac)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = vf_lamp_dir;
            hit.mat = vf_mat_lamp_disc; hit.uv = float2(radFrac, 0.0f);
        }
        // C-stand lower & upper vertical riser.
        if (vf_hit_vcyl(ro, rd, float2(1.30f, -1.14f), 0.04f, 0.88f, 0.022f, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        if (vf_hit_vcyl(ro, rd, float2(1.30f, -1.14f), 0.88f, 1.67f, 0.016f, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        // Grip head sphere.
        if (vf_hit_sphere(ro, rd, float3(1.30f, 1.62f, -1.14f), 0.036f, tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        // Angled gobo/boom arm passing through grip head into lamp housing.
        if (vf_hit_cyl(ro, rd, float3(1.52f, 1.74f, -1.30f), float3(1.15f, 1.54f, -1.03f),
                       0.011f, true, tMin, hit.t, t, n, inner)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        // 3 staggered splayed turtle-base legs.
        if (vf_hit_cyl(ro, rd, float3(1.30f, 0.13f, -1.14f), float3(1.64f, 0.015f, -0.98f),
                       0.014f, true, tMin, hit.t, t, n, inner)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        if (vf_hit_cyl(ro, rd, float3(1.30f, 0.17f, -1.14f), float3(0.99f, 0.015f, -0.92f),
                       0.014f, true, tMin, hit.t, t, n, inner)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        if (vf_hit_cyl(ro, rd, float3(1.30f, 0.21f, -1.14f), float3(1.27f, 0.015f, -1.52f),
                       0.014f, true, tMin, hit.t, t, n, inner)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
    }

    // 4. Square matte concrete column at (1.95, 0..3.6, -2.55).
    if (vf_hit_aabb(ro, invRd, float3(1.74f, 0.0f, -2.76f), float3(2.16f, 3.60f, -2.34f), tMin, hit.t, t, n)) {
        hit.t = t; hit.p = ro + rd * t;
        hit.n = vf_bevel_box_normal(hit.p, n, float3(1.95f, 1.80f, -2.55f), float3(0.21f, 1.80f, 0.21f), 0.008f, 0.55f);
        hit.mat = vf_mat_column;
    }

    // 5. Back-wall architectural pilasters & framed acoustic panel.
    if (rd.z < 0.0f || ro.z < -3.35f) {
        if (vf_hit_aabb(ro, invRd, float3(-2.97f, 0.0f, -3.60f), float3(-2.73f, 3.60f, -3.47f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_wall;
        }
        if (vf_hit_aabb(ro, invRd, float3(-0.57f, 0.0f, -3.60f), float3(-0.33f, 3.60f, -3.47f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_wall;
        }
        if (vf_hit_aabb(ro, invRd, float3(2.33f, 0.0f, -3.60f), float3(2.57f, 3.60f, -3.47f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_wall;
        }
        // Framed dark-charcoal slatted acoustic panel at (0.85, 1.85, -3.54).
        if (vf_hit_aabb(ro, invRd, float3(0.23f, 1.13f, -3.60f), float3(1.47f, 2.57f, -3.50f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_acoustic;
        }
    }

    // 6. Ceiling beams & two suspended linear studio practical light tubes.
    if (rd.y > 0.0f || ro.y > 2.95f) {
        const float beamZ[4] = { -2.40f, -0.60f, 1.20f, 2.80f };
        for (int i = 0; i < 4; ++i) {
            float bz = beamZ[i];
            if (vf_hit_aabb(ro, invRd, float3(-3.40f, 3.35f, bz - 0.11f), float3(3.40f, 3.60f, bz + 0.11f),
                            tMin, hit.t, t, n)) {
                hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_ceiling;
            }
        }
        const float tubeZ[2] = { -1.45f, 1.65f };
        for (int i = 0; i < 2; ++i) {
            float tz = tubeZ[i];
            if (vf_hit_aabb(ro, invRd, float3(-0.90f, 3.04f, tz - 0.045f), float3(0.90f, 3.10f, tz + 0.045f),
                            tMin, hit.t, t, n)) {
                hit.t = t; hit.p = ro + rd * t; hit.n = n;
                hit.mat = (n.y < -0.5f) ? vf_mat_tube_light : vf_mat_black_metal;
                hit.aux = float(i);
            }
            if (vf_hit_vcyl(ro, rd, float2(-0.72f, tz), 3.10f, 3.60f, 0.004f, tMin, hit.t, t, n)) {
                hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
            }
            if (vf_hit_vcyl(ro, rd, float2(0.72f, tz), 3.10f, 3.60f, 0.004f, tMin, hit.t, t, n)) {
                hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
            }
        }
    }

    // 7. Rear-wall console/shelf & framed minimalist panel (PiP reverse view & chrome reflection).
    if (rd.z > 0.0f || ro.z > 3.10f) {
        if (vf_hit_aabb(ro, invRd, float3(-1.82f, 0.0f, 3.20f), float3(-0.08f, 0.80f, 3.74f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_pedestal;
        }
        if (vf_hit_aabb(ro, invRd, float3(-1.86f, 0.80f, 3.17f), float3(-0.04f, 0.85f, 3.76f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_oak;
        }
        if (vf_hit_aabb(ro, invRd, float3(-1.60f, 1.32f, 3.72f), float3(-0.30f, 2.34f, 3.80f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_rear_art;
        }
        // Subtle door-frame trim around recessed rear doorway.
        if (vf_hit_aabb(ro, invRd, float3(0.49f, 0.0f, 3.77f), float3(0.55f, 2.44f, 3.80f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        if (vf_hit_aabb(ro, invRd, float3(1.65f, 0.0f, 3.77f), float3(1.71f, 2.44f, 3.80f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
        if (vf_hit_aabb(ro, invRd, float3(0.49f, 2.38f, 3.77f), float3(1.71f, 2.44f, 3.80f), tMin, hit.t, t, n)) {
            hit.t = t; hit.p = ro + rd * t; hit.n = n; hit.mat = vf_mat_black_metal;
        }
    }

    return hit;
}

// MARK: - Windows, HDR Sky, Shadows, AO & BRDF Helpers

// Returns 1.0 on open glass, 0.0 on matte-black 3x4 industrial steel mullions/frame.
static inline float vf_mullion_glass_mask(float u, float v, float w, float h, float aa) {
    float dFrame = min(min(u, 1.0f - u) * w, min(v, 1.0f - v) * h) - 0.042f;
    float fu = fract(u * 3.0f);
    float fv = fract(v * 4.0f);
    float dCol = min(fu, 1.0f - fu) * (w / 3.0f) - 0.013f;
    float dRow = min(fv, 1.0f - fv) * (h / 4.0f) - 0.012f;
    float dMid = abs(v - 0.5f) * h - 0.019f;
    float dGlass = min(min(dFrame, dMid), min(dCol, dRow));
    float e = max(aa, 0.0008f);
    return smoothstep(-e, e, dGlass);
}

// Bright HDR 6500K exterior sky (3.2..7.5 linear) + soft cloud break + distant hazy skyline.
static inline float3 vf_sim_sky(float3 rd) {
    float elev = clamp(rd.y, -0.35f, 0.85f);
    float upT = clamp((elev + 0.05f) / 0.55f, 0.0f, 1.0f);
    float3 horizon = float3(3.15f, 3.40f, 3.80f);
    float3 zenith = float3(2.85f, 3.30f, 4.18f);
    float3 sky = mix(horizon, zenith, upT);

    // Subtle soft overcast cloud-bank modulation.
    float az = atan2(rd.z, -rd.x);
    float cloud = vf_fbm3(float2(az * 2.8f + 1.4f, elev * 5.2f + 0.6f));
    sky *= mix(0.84f, 1.24f, cloud);

    // Bright sun-break highlights for genuine HDR roll-off, zebras, and false-color yellow/red.
    float sunDot = max(dot(rd, vf_sun_dir), 0.0f);
    float glowDot = max(dot(rd, vf_sky_glow_dir), 0.0f);
    sky += float3(1.00f, 0.99f, 0.96f) * (3.6f * vf_pow_pos(sunDot, 10.0f) + 1.4f * vf_pow_pos(sunDot, 3.0f));
    sky += float3(0.96f, 0.99f, 1.04f) * (3.1f * vf_pow_pos(glowDot, 12.0f) + 0.9f * vf_pow_pos(glowDot, 3.0f));

    // Faint distant architectural skyline silhouette in the bottom row of window panes.
    float bCoord = az * 19.0f + 4.2f;
    float bId = floor(bCoord);
    float bFrac = fract(bCoord);
    float bh = vf_hash21(float2(bId, 3.17f));
    float bSub = vf_hash21(float2(bId, 9.41f));
    float roof = -0.095f + 0.085f * bh + ((bFrac > 0.28f && bFrac < 0.68f && bSub > 0.55f) ? 0.024f : 0.0f);
    float farId = floor(az * 11.0f - 1.7f);
    float farRoof = -0.075f + 0.075f * vf_hash21(float2(farId, 6.83f));

    float farMask = 1.0f - smoothstep(farRoof - 0.004f, farRoof + 0.004f, rd.y);
    float nearMask = 1.0f - smoothstep(roof - 0.003f, roof + 0.003f, rd.y);
    float3 farCol = float3(1.55f, 1.74f, 2.02f);
    float3 nearCol = mix(float3(0.58f, 0.66f, 0.78f), float3(1.05f, 1.18f, 1.38f), clamp((rd.y + 0.16f) * 6.0f, 0.0f, 1.0f));
    sky = mix(sky, farCol, farMask * 0.78f);
    sky = mix(sky, nearCol, nearMask * 0.90f);

    return min(sky, float3(7.6f));
}

// Evaluates recessed window glass + 3D-parallax matte-black steel mullions.
static inline float3 vf_eval_window_pane(vf_Hit hit, float3 rd, float footprint, thread bool &outIsGlass) {
    bool isLeft = (hit.mat == vf_mat_window_left);
    float w = isLeft ? (vf_lwin_z1 - vf_lwin_z0) : (vf_bwin_x1 - vf_bwin_x0);
    float h = isLeft ? (vf_lwin_y1 - vf_lwin_y0) : (vf_bwin_y1 - vf_bwin_y0);
    float2 uvBack = isLeft
        ? float2((hit.p.z - vf_lwin_z0) / w, (hit.p.y - vf_lwin_y0) / h)
        : float2((hit.p.x - vf_bwin_x0) / w, (hit.p.y - vf_bwin_y0) / h);

    // 4.5 cm deep extruded steel mullion parallax check.
    float cosA = max(abs(dot(rd, hit.n)), 0.22f);
    float3 pFront = hit.p - rd * (0.045f / cosA);
    float2 uvFront = isLeft
        ? float2((pFront.z - vf_lwin_z0) / w, (pFront.y - vf_lwin_y0) / h)
        : float2((pFront.x - vf_bwin_x0) / w, (pFront.y - vf_bwin_y0) / h);

    float aa = clamp(footprint * 0.9f, 0.0012f, 0.032f);
    float gBack = vf_mullion_glass_mask(uvBack.x, uvBack.y, w, h, aa);
    float gFront = vf_mullion_glass_mask(uvFront.x, uvFront.y, w, h, aa);
    float glass = min(gBack, gFront);
    outIsGlass = (glass > 0.5f);

    // Side of steel mullion catches a faint cool sky rim; front face is deep matte-black steel.
    float3 frontSteel = float3(0.018f, 0.020f, 0.024f);
    float3 sideSteel = float3(0.055f, 0.064f, 0.078f);
    float sideFrac = clamp(gFront - gBack, 0.0f, 1.0f);
    float3 steelCol = mix(frontSteel, sideSteel, sideFrac);

    // Subtle glass-edge darkening right next to the steel muntins.
    float3 skyCol = vf_sim_sky(rd);
    float edgeGlow = mix(0.88f, 1.0f, vf_mullion_glass_mask(uvBack.x, uvBack.y, w, h, 0.035f));
    return mix(steelCol, skyCol * edgeGlow, glass);
}

// Projects crisp-yet-soft 3x4 mullion-framed 6500K daylight patches from the left window.
static inline float vf_window_sun_mask(float3 p) {
    if (p.x <= -3.395f) {
        return 0.0f;
    }
    float tInner = (-3.40f - p.x) / vf_sun_dir.x;
    float tGlass = (-3.58f - p.x) / vf_sun_dir.x;
    if (tInner <= 0.0f) {
        return 0.0f;
    }
    float3 pi = p + vf_sun_dir * tInner;
    float3 pg = p + vf_sun_dir * tGlass;
    float soft = 0.018f + 0.019f * tInner;

    // Inner plaster reveal aperture clip.
    float iz = smoothstep(vf_lwin_z0 - soft, vf_lwin_z0 + soft, pi.z) *
               (1.0f - smoothstep(vf_lwin_z1 - soft, vf_lwin_z1 + soft, pi.z));
    float iy = smoothstep(vf_lwin_y0 - soft, vf_lwin_y0 + soft, pi.y) *
               (1.0f - smoothstep(vf_lwin_y1 - soft, vf_lwin_y1 + soft, pi.y));
    float openMask = iz * iy;
    if (openMask <= 0.001f) {
        return 0.0f;
    }
    float w = vf_lwin_z1 - vf_lwin_z0;
    float h = vf_lwin_y1 - vf_lwin_y0;
    float u = (pg.z - vf_lwin_z0) / w;
    float v = (pg.y - vf_lwin_y0) / h;
    float mul = vf_mullion_glass_mask(u, v, w, h, soft * 0.65f);
    return openMask * mul;
}

static inline float vf_sphere_soft_shadow(float3 ro, float3 rd, float3 c, float r, float tMax, float k) {
    float3 oc = ro - c;
    float b = dot(oc, rd);
    if (b >= 0.0f) {
        return 1.0f;
    }
    float tClosest = -b;
    if (tClosest - r >= tMax) {
        return 1.0f;
    }
    float c2 = dot(oc, oc) - r * r;
    float h = b * b - c2;
    if (h >= 0.0f) {
        float tHit = -b - sqrt(max(h, 0.0f));
        return (tHit > 0.002f && tHit < tMax) ? 0.0f : 1.0f;
    }
    if (tClosest >= tMax) {
        return 1.0f;
    }
    float dCenter = sqrt(max(dot(oc, oc) - b * b, 0.0f));
    float dSurf = max(dCenter - r, 0.0f);
    float s = clamp(k * dSurf / max(tClosest, 0.02f), 0.0f, 1.0f);
    return s * s * (3.0f - 2.0f * s);
}

static inline float vf_sd_box(float3 p, float3 c, float3 he) {
    float3 q = abs(p - c) - he;
    return length(max(q, float3(0.0f))) + min(vf_max3(q), 0.0f);
}

static inline float vf_aabb_soft_shadow(float3 ro, float3 rd, float3 invRd,
                                        float3 c, float3 he, float tMax, float k, bool soft) {
    if (!soft) {
        float3 h0 = (c - he - ro) * invRd;
        float3 h1 = (c + he - ro) * invRd;
        float3 hsm = min(h0, h1);
        float3 hbg = max(h0, h1);
        float htN = max(hsm.x, max(hsm.y, hsm.z));
        float htF = min(hbg.x, min(hbg.y, hbg.z));
        return (htN <= htF && htN > 0.003f && htN < tMax) ? 0.0f : 1.0f;
    }
    float pad = min(0.24f, tMax / max(k, 1.0f));
    float3 t0 = (c - he - pad - ro) * invRd;
    float3 t1 = (c + he + pad - ro) * invRd;
    float3 tsm = min(t0, t1);
    float3 tbg = max(t0, t1);
    float tN = max(tsm.x, max(tsm.y, tsm.z));
    float tF = min(tbg.x, min(tbg.y, tbg.z));
    if (tF <= 0.008f || tN >= tMax || tN > tF) {
        return 1.0f;
    }
    // Exact hard-hit check prevents tunneling through thin slabs.
    float3 h0 = (c - he - ro) * invRd;
    float3 h1 = (c + he - ro) * invRd;
    float3 hsm = min(h0, h1);
    float3 hbg = max(h0, h1);
    float htN = max(hsm.x, max(hsm.y, hsm.z));
    float htF = min(hbg.x, min(hbg.y, hbg.z));
    if (htN <= htF && htN > 0.0025f && htN < tMax) {
        return 0.0f;
    }
    float t = max(tN, 0.012f);
    float tEnd = min(tF, tMax);
    float res = 1.0f;
    for (int i = 0; i < 5; ++i) {
        if (t >= tEnd) {
            break;
        }
        float d = vf_sd_box(ro + rd * t, c, he);
        if (d <= 0.0005f) {
            return 0.0f;
        }
        res = min(res, k * d / t);
        t += max(d, 0.016f);
    }
    res = clamp(res, 0.0f, 1.0f);
    return res * res * (3.0f - 2.0f * res);
}

static inline float vf_sim_shadow(float3 ro, float3 rd, float tMax, float k, bool soft) {
    float3 invRd = vf_safe_inv_dir(rd);
    float s = 1.0f;
    s = min(s, vf_sphere_soft_shadow(ro, rd, vf_chrome_pos, vf_sphere_r, tMax, k));
    s = min(s, vf_sphere_soft_shadow(ro, rd, vf_grey_pos, vf_sphere_r, tMax, k));
    if (s <= 0.002f) {
        return 0.0f;
    }
    // Tabletop & pedestal.
    s = min(s, vf_aabb_soft_shadow(ro, rd, invRd, float3(0.0f, 0.7525f, -0.55f),
                                   float3(0.66f, 0.0275f, 0.33f), tMax, k, soft));
    s = min(s, vf_aabb_soft_shadow(ro, rd, invRd, float3(0.0f, 0.35f, -0.55f),
                                   float3(0.54f, 0.35f, 0.24f), tMax, k, soft));
    // Concrete column.
    s = min(s, vf_aabb_soft_shadow(ro, rd, invRd, float3(1.95f, 1.80f, -2.55f),
                                   float3(0.21f, 1.80f, 0.21f), tMax, k, soft));
    if (s <= 0.002f) {
        return 0.0f;
    }
    // ColorChecker OBB.
    float3 d = ro - vf_cc_center;
    float3 lro = float3(dot(d, vf_cc_ax), dot(d, vf_cc_ay), dot(d, vf_cc_az));
    float3 lrd = float3(dot(rd, vf_cc_ax), dot(rd, vf_cc_ay), dot(rd, vf_cc_az));
    s = min(s, vf_aabb_soft_shadow(lro, lrd, vf_safe_inv_dir(lrd), float3(0.0f), vf_cc_he, tMax, k, soft));
    return s;
}

static inline float vf_sphere_occ(float3 p, float3 n, float3 c, float r) {
    float3 di = c - p;
    float l2 = max(dot(di, di), r * r + 1e-4f);
    float l = sqrt(l2);
    float nl = clamp(dot(n, di) / l, 0.0f, 1.0f);
    return nl * (r * r) / l2;
}

static inline float vf_sim_ao(float3 p, float3 n) {
    float ao = 1.0f;
    // Analytical sphere AO (rich soft contact pool beneath both spheres on the tabletop).
    ao *= 1.0f - 0.92f * vf_sphere_occ(p, n, vf_chrome_pos, vf_sphere_r);
    ao *= 1.0f - 0.92f * vf_sphere_occ(p, n, vf_grey_pos, vf_sphere_r);

    // Tabletop contact AO around base pucks and ColorChecker bottom edge.
    if (abs(p.y - 0.78f) < 0.02f && n.y > 0.5f) {
        float dc = length(p.xz - vf_chrome_pos.xz);
        float dg = length(p.xz - vf_grey_pos.xz);
        ao *= mix(0.22f, 1.0f, smoothstep(0.042f, 0.095f, dc));
        ao *= mix(0.22f, 1.0f, smoothstep(0.042f, 0.095f, dg));
        float2 ccD = abs(p.xz - float2(-0.01f, -0.34f)) - float2(0.125f, 0.028f);
        float dCard = length(max(ccD, float2(0.0f)));
        ao *= mix(0.26f, 1.0f, smoothstep(0.0f, 0.085f, dCard));
    }

    // Floor contact AO beneath plinth pedestal, column, and C-stand base.
    if (p.y < 0.08f) {
        float2 pd = abs(p.xz - float2(0.0f, -0.55f)) - float2(0.50f, 0.21f);
        ao *= mix(0.18f, 1.0f, smoothstep(0.0f, 0.42f, length(max(pd, float2(0.0f)))));
        float2 cd = abs(p.xz - float2(1.95f, -2.55f)) - float2(0.21f, 0.21f);
        ao *= mix(0.35f, 1.0f, smoothstep(0.0f, 0.35f, length(max(cd, float2(0.0f)))));
        ao *= mix(0.52f, 1.0f, smoothstep(0.05f, 0.38f, length(p.xz - float2(1.30f, -1.14f))));
    }

    // Under-tabletop overhang darkening on the pedestal.
    if (p.y < 0.725f && p.y > 0.45f && abs(p.x) < 0.56f && abs(p.z + 0.55f) < 0.26f) {
        ao *= mix(0.32f, 1.0f, smoothstep(0.0f, 0.22f, 0.725f - p.y));
    }

    // Room wall/floor/ceiling architectural corner & crease AO.
    float dx = min(p.x - vf_room_min.x, vf_room_max.x - p.x);
    float dy = min(p.y - vf_room_min.y, vf_room_max.y - p.y);
    float dz = min(p.z - vf_room_min.z, vf_room_max.z - p.z);
    if (dx >= -0.01f && dz >= -0.01f) {
        float cx = smoothstep(0.0f, 0.58f, max(dx, 0.0f));
        float cy = smoothstep(0.0f, 0.46f, max(dy, 0.0f));
        float cz = smoothstep(0.0f, 0.58f, max(dz, 0.0f));
        float edgeXY = mix(0.58f, 1.0f, max(cx, cy));
        float edgeZY = mix(0.58f, 1.0f, max(cz, cy));
        float edgeXZ = mix(0.55f, 1.0f, max(cx, cz));
        ao *= edgeXY * edgeZY * edgeXZ;
    }

    return clamp(ao, 0.08f, 1.0f);
}

static inline float vf_oren_nayar(float3 n, float3 v, float3 l, float sigma) {
    float ndl = max(dot(n, l), 0.0f);
    if (ndl <= 0.0f) {
        return 0.0f;
    }
    if (sigma <= 0.001f) {
        return ndl;
    }
    float ndv = max(dot(n, v), 1e-4f);
    float s2 = sigma * sigma;
    float a = 1.0f - 0.5f * s2 / (s2 + 0.33f);
    float b = 0.45f * s2 / (s2 + 0.09f);
    float3 lp = l - n * ndl;
    float3 vp = v - n * ndv;
    float lpLen = length(lp);
    float vpLen = length(vp);
    float cosPhi = (lpLen > 1e-4f && vpLen > 1e-4f) ? max(dot(lp, vp) / (lpLen * vpLen), 0.0f) : 0.0f;
    float minC = min(ndl, ndv);
    float maxC = max(ndl, ndv);
    float sinAlpha = sqrt(max(1.0f - minC * minC, 0.0f));
    float tanBeta = sqrt(max(1.0f - maxC * maxC, 0.0f)) / max(maxC, 0.08f);
    return ndl * (a + b * cosPhi * sinAlpha * min(tanBeta, 2.5f));
}

// Cook-Torrance GGX specular (scaled by pi to match 1/pi-prefolded diffuse illuminances).
static inline float3 vf_ggx_spec(float3 n, float3 v, float3 l, float rough, float3 f0) {
    float ndl = max(dot(n, l), 0.0f);
    if (ndl <= 0.0f) {
        return float3(0.0f);
    }
    float ndv = max(dot(n, v), 1e-3f);
    float3 h = vf_safe_norm(l + v, n);
    float ndh = max(dot(n, h), 0.0f);
    float vdh = max(dot(v, h), 0.0f);
    float a = max(rough * rough, 0.02f);
    float a2 = a * a;
    float denom = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float d = a2 / max(vf_pi * denom * denom, 1e-6f);
    float k = (rough + 1.0f) * (rough + 1.0f) * 0.125f;
    float gv = ndv / (ndv * (1.0f - k) + k);
    float gl = ndl / (ndl * (1.0f - k) + k);
    float3 f = f0 + (1.0f - f0) * vf_pow5(1.0f - vdh);
    return min((d * gv * gl * f * vf_pi) / max(4.0f * ndv, 1e-3f), float3(10.0f));
}

// Fast analytical blurred reflection of the two HDR windows for honed concrete & smoked oak.
static inline float3 vf_eval_window_sheen(float3 p, float3 reflDir, float rough) {
    float3 acc = float3(0.0f);
    if (reflDir.x < -0.02f) {
        float t = (-3.40f - p.x) / reflDir.x;
        if (t > 0.0f && t < 14.0f) {
            float3 wp = p + reflDir * t;
            float blur = 0.04f + rough * t * 0.38f;
            float mz = smoothstep(vf_lwin_z0 - blur, vf_lwin_z0 + blur, wp.z) *
                       (1.0f - smoothstep(vf_lwin_z1 - blur, vf_lwin_z1 + blur, wp.z));
            float my = smoothstep(vf_lwin_y0 - blur, vf_lwin_y0 + blur, wp.y) *
                       (1.0f - smoothstep(vf_lwin_y1 - blur, vf_lwin_y1 + blur, wp.y));
            if (mz * my > 0.001f) {
                float w = vf_lwin_z1 - vf_lwin_z0;
                float h = vf_lwin_y1 - vf_lwin_y0;
                float u = clamp((wp.z - vf_lwin_z0) / w, 0.0f, 1.0f);
                float v = clamp((wp.y - vf_lwin_y0) / h, 0.0f, 1.0f);
                float mul = mix(vf_mullion_glass_mask(u, v, w, h, blur * 0.55f), 0.84f, clamp(blur * 2.0f, 0.0f, 1.0f));
                acc += float3(2.85f, 3.20f, 3.80f) * (mz * my * mul);
            }
        }
    }
    if (reflDir.z < -0.02f) {
        float t = (-3.60f - p.z) / reflDir.z;
        if (t > 0.0f && t < 14.0f) {
            float3 wp = p + reflDir * t;
            float blur = 0.04f + rough * t * 0.38f;
            float mx = smoothstep(vf_bwin_x0 - blur, vf_bwin_x0 + blur, wp.x) *
                       (1.0f - smoothstep(vf_bwin_x1 - blur, vf_bwin_x1 + blur, wp.x));
            float my = smoothstep(vf_bwin_y0 - blur, vf_bwin_y0 + blur, wp.y) *
                       (1.0f - smoothstep(vf_bwin_y1 - blur, vf_bwin_y1 + blur, wp.y));
            if (mx * my > 0.001f) {
                float w = vf_bwin_x1 - vf_bwin_x0;
                float h = vf_bwin_y1 - vf_bwin_y0;
                float u = clamp((wp.x - vf_bwin_x0) / w, 0.0f, 1.0f);
                float v = clamp((wp.y - vf_bwin_y0) / h, 0.0f, 1.0f);
                float mul = mix(vf_mullion_glass_mask(u, v, w, h, blur * 0.55f), 0.84f, clamp(blur * 2.0f, 0.0f, 1.0f));
                acc += float3(3.10f, 3.45f, 4.05f) * (mx * my * mul);
            }
        }
    }
    return acc;
}

static inline float3 vf_colorchecker_albedo(float2 xy, float footprint) {
    const float3 bezel = float3(0.018f, 0.019f, 0.021f);
    const float cellW = 0.041f;
    const float cellH = 0.039f;
    const float gap = 0.0020f;

    float u = (xy.x + 0.123f) / cellW; // 0..6 left -> right
    float v = (0.079f - xy.y) / cellH; // 0..4 top -> bottom
    int col = clamp(int(floor(u)), 0, 5);
    int row = clamp(int(floor(v)), 0, 3);

    float dx = min(fract(u), 1.0f - fract(u)) * cellW - gap;
    float dy = min(fract(v), 1.0f - fract(v)) * cellH - gap;
    float inside = min(min(u, 6.0f - u) * cellW, min(v, 4.0f - v) * cellH) - gap;
    float dPatch = min(min(dx, dy), inside);

    float aa = clamp(footprint * 0.85f, 0.00025f, 0.0038f);
    float mask = smoothstep(-aa, aa, dPatch);
    float3 patchCol = vf_macbeth[uint(row * 6 + col)];

    // Subtle crisp registration mark / micro-label bar along the bottom matte-black bezel.
    float3 frameCol = bezel;
    float dBar = max(abs(xy.x + 0.102f) - 0.018f, abs(xy.y + 0.0825f) - 0.0011f);
    frameCol = mix(frameCol, float3(0.24f, 0.24f, 0.24f), 1.0f - smoothstep(-aa, aa, dBar));
    float2 cTick = abs(abs(xy) - float2(0.126f, 0.082f));
    float dTick = min(max(cTick.x - 0.0025f, cTick.y - 0.0006f), max(cTick.x - 0.0006f, cTick.y - 0.0025f));
    frameCol = mix(frameCol, float3(0.30f, 0.30f, 0.30f), 1.0f - smoothstep(-aa, aa, dTick));

    return mix(frameCol, patchCol, mask);
}

// MARK: - Surface Shading (Non-Recursive; shared by primary & chrome-bounce rays)

static inline float3 vf_sim_shade_surface(vf_Hit hit, float3 rd, float footprint,
                                          bool isPrimary, thread bool &outIsSky) {
    outIsSky = false;

    // Emissive / exterior surfaces return immediately.
    if (hit.mat == vf_mat_window_left || hit.mat == vf_mat_window_back) {
        return vf_eval_window_pane(hit, rd, footprint, outIsSky);
    }
    if (hit.mat == vf_mat_lamp_disc) {
        float r = clamp(hit.uv.x, 0.0f, 1.0f);
        float profile = mix(5.8f, 3.1f, smoothstep(0.0f, 1.0f, r * r));
        float rim = 1.0f - smoothstep(0.92f, 1.0f, r);
        // Subtle Fresnel-lens concentric texture.
        float rings = 1.0f + 0.035f * cos(r * 38.0f) * (1.0f - r);
        return float3(1.00f, 0.62f, 0.30f) * (profile * rings * mix(0.25f, 1.0f, rim));
    }
    if (hit.mat == vf_mat_tube_light) {
        float3 tint = (hit.aux > 0.5f) ? float3(1.04f, 0.94f, 0.80f) : float3(0.98f, 0.99f, 1.02f);
        float endFade = 1.0f - smoothstep(0.84f, 0.90f, abs(hit.p.x));
        return tint * mix(0.3f, 3.1f, endFade);
    }
    if (hit.mat == vf_mat_chrome) {
        return float3(0.35f, 0.37f, 0.40f);
    }

    float3 p = hit.p;
    float3 n = hit.n;
    float3 v = -rd;
    float aa = clamp(footprint, 0.0008f, 0.05f);

    // Material parameters (linear BT.709).
    float3 albedo = float3(0.24f);
    float rough = 0.78f;
    float3 f0 = float3(0.03f);
    float orenSigma = 0.0f;
    float3 emissive = float3(0.0f);
    bool wantsSheen = false;

    switch (hit.mat) {
        case vf_mat_wall: {
            float2 wuv = (abs(n.x) > 0.5f) ? p.zy : p.xy;
            float n1 = vf_fbm3(wuv * 0.95f + float2(2.3f, 1.1f));
            float n2 = vf_vnoise(wuv * 4.8f);
            float base = mix(0.215f, 0.285f, n1) + (n2 - 0.5f) * 0.018f;
            albedo = float3(base * 1.015f, base * 1.002f, base * 0.982f);
            // Subtle architectural formwork panel seams.
            float sy = min(fract(p.y / 1.20f), 1.0f - fract(p.y / 1.20f)) * 1.20f;
            float sx = min(fract((wuv.x + 0.9f) / 1.80f), 1.0f - fract((wuv.x + 0.9f) / 1.80f)) * 1.80f;
            float seam = min(smoothstep(0.002f, 0.002f + aa * 1.5f, sy),
                             smoothstep(0.002f, 0.002f + aa * 1.5f, sx));
            albedo *= mix(0.86f, 1.0f, seam);
            // Crisp recessed panel molding detail on the back wall between pilasters.
            if (n.z > 0.5f && p.z < -3.55f && p.x > -0.25f && p.x < 2.25f && p.y > 0.28f && p.y < 3.05f) {
                float2 mp = abs(float2(p.x - 1.00f, p.y - 1.66f)) - float2(1.12f, 1.26f);
                float md = abs(max(mp.x, mp.y));
                float groove = smoothstep(0.004f, 0.004f + aa * 1.4f, md);
                albedo *= mix(0.76f, 1.0f, groove);
            }
            // Dark charcoal baseboard (y < 0.12 m) with crisp shadow-reveal line.
            float bb = 1.0f - smoothstep(0.118f - aa * 0.5f, 0.120f + aa * 0.5f, p.y);
            float bbGroove = smoothstep(0.0025f, 0.0025f + aa, abs(p.y - 0.121f));
            albedo = mix(albedo * mix(0.45f, 1.0f, bbGroove), float3(0.036f, 0.038f, 0.042f), bb);
            rough = mix(0.84f, 0.48f, bb);
            f0 = float3(mix(0.025f, 0.04f, bb));
            orenSigma = 0.22f * (1.0f - bb);
            break;
        }
        case vf_mat_column: {
            float2 cuv = (abs(n.x) > 0.5f) ? p.zy : p.xy;
            float n1 = vf_fbm3(cuv * 1.4f + float2(5.7f, 0.4f));
            float base = mix(0.195f, 0.255f, n1);
            albedo = float3(base * 1.00f, base * 1.00f, base * 0.995f);
            float sy = min(fract(p.y / 1.20f), 1.0f - fract(p.y / 1.20f)) * 1.20f;
            albedo *= mix(0.84f, 1.0f, smoothstep(0.0025f, 0.0025f + aa * 1.5f, sy));
            float bb = 1.0f - smoothstep(0.118f - aa * 0.5f, 0.120f + aa * 0.5f, p.y);
            albedo = mix(albedo, float3(0.036f, 0.038f, 0.042f), bb);
            rough = 0.80f;
            f0 = float3(0.028f);
            orenSigma = 0.20f;
            break;
        }
        case vf_mat_floor: {
            float n1 = vf_fbm3(p.xz * 0.85f + float2(-3.1f, 4.2f));
            float n2 = vf_vnoise(p.xz * 3.9f);
            float base = mix(0.115f, 0.165f, n1) + (n2 - 0.5f) * 0.014f;
            albedo = float3(base * 0.99f, base * 1.00f, base * 1.02f);
            // 1.2 m poured-concrete expansion-joint seams (AA'd and faded at grazing angles).
            float jx = min(fract((p.x + 0.6f) / 1.20f), 1.0f - fract((p.x + 0.6f) / 1.20f)) * 1.20f;
            float jz = min(fract((p.z + 0.2f) / 1.20f), 1.0f - fract((p.z + 0.2f) / 1.20f)) * 1.20f;
            float jw = max(aa * 1.2f, 0.0025f);
            float joint = min(smoothstep(0.0022f, 0.0022f + jw, jx), smoothstep(0.0022f, 0.0022f + jw, jz));
            float jointFade = 1.0f - smoothstep(0.018f, 0.06f, aa);
            albedo *= mix(1.0f, mix(0.46f, 1.0f, joint), jointFade);
            rough = mix(0.27f, 0.39f, n1);
            f0 = float3(0.042f);
            wantsSheen = true;
            break;
        }
        case vf_mat_ceiling: {
            float n1 = vf_fbm3(p.xz * 0.75f + float2(1.7f, -2.4f));
            float base = mix(0.20f, 0.25f, n1);
            if (p.y < 3.58f) {
                base *= 0.86f; // Subtle tonal step on concrete ceiling beams.
            }
            albedo = float3(base * 1.00f, base * 1.00f, base * 1.01f);
            rough = 0.88f;
            f0 = float3(0.02f);
            break;
        }
        case vf_mat_reveal: {
            float n1 = vf_vnoise(p.xy * 3.0f + p.z * 2.0f);
            albedo = float3(0.32f, 0.32f, 0.315f) * mix(0.95f, 1.05f, n1);
            rough = 0.82f;
            f0 = float3(0.025f);
            // Rich soft 6500K daylight flooding the deep plaster jambs & head.
            float depthGlow = mix(0.48f, 1.65f, hit.aux);
            emissive = albedo * float3(0.90f, 0.98f, 1.12f) * depthGlow;
            break;
        }
        case vf_mat_sill: {
            albedo = float3(0.085f, 0.088f, 0.094f);
            rough = 0.34f;
            f0 = float3(0.045f);
            float depthGlow = mix(0.55f, 1.95f, hit.aux);
            emissive = albedo * float3(0.90f, 0.98f, 1.12f) * depthGlow;
            wantsSheen = true;
            break;
        }
        case vf_mat_oak: {
            // Dark smoked-oak plank tabletop with subtle fine wood grain.
            float plankCoord = (p.z + 0.88f) / 0.132f;
            float plankId = floor(plankCoord);
            float plankFrac = fract(plankCoord);
            float pShift = vf_hash21(float2(plankId, 4.3f));
            float warp = vf_vnoise(float2(p.x * 2.2f + pShift * 11.0f, p.z * 9.0f)) * 0.45f;
            float grain = vf_fbm3(float2(p.x * 3.1f + pShift * 7.0f, (p.z + warp * 0.08f) * 42.0f));
            float fine = 0.5f + 0.5f * sin((p.z * 140.0f + grain * 9.0f + pShift * 19.0f));
            float grainFade = 1.0f - smoothstep(0.004f, 0.016f, aa);
            float gMix = mix(grain, mix(grain, fine, 0.32f), grainFade);
            float3 darkOak = float3(0.056f, 0.037f, 0.024f);
            float3 warmOak = float3(0.104f, 0.070f, 0.046f);
            albedo = mix(darkOak, warmOak, gMix) * mix(0.88f, 1.12f, pShift);
            float seamD = min(plankFrac, 1.0f - plankFrac) * 0.132f;
            float seam = smoothstep(0.0009f, 0.0009f + clamp(aa, 0.0006f, 0.006f), seamD);
            if (n.y > 0.5f) {
                albedo *= mix(0.45f, 1.0f, seam);
            }
            rough = mix(0.32f, 0.46f, 1.0f - gMix);
            f0 = float3(0.038f);
            wantsSheen = true;
            break;
        }
        case vf_mat_pedestal: {
            float2 puv = (abs(n.x) > 0.5f) ? p.zy : p.xy;
            float n1 = vf_fbm3(puv * 2.4f + float2(8.1f, 2.9f));
            float base = mix(0.058f, 0.082f, n1);
            albedo = float3(base * 0.99f, base * 1.00f, base * 1.02f);
            rough = 0.62f;
            f0 = float3(0.035f);
            break;
        }
        case vf_mat_dark_gap: {
            albedo = float3(0.012f, 0.013f, 0.015f);
            rough = 0.75f;
            f0 = float3(0.02f);
            break;
        }
        case vf_mat_black_metal: {
            albedo = float3(0.022f, 0.023f, 0.026f);
            rough = 0.36f;
            f0 = float3(0.06f);
            break;
        }
        case vf_mat_lamp_body: {
            float axial = dot(p - vf_lamp_pos, -vf_lamp_dir);
            float fins = 0.5f + 0.5f * cos(axial * 190.0f);
            float finZone = smoothstep(0.04f, 0.06f, axial) * (1.0f - smoothstep(0.18f, 0.20f, axial));
            albedo = float3(0.020f, 0.021f, 0.024f) * mix(1.0f, mix(0.55f, 1.25f, fins), finZone);
            rough = 0.34f;
            f0 = float3(0.065f);
            break;
        }
        case vf_mat_snoot: {
            albedo = float3(0.018f, 0.019f, 0.022f);
            rough = 0.38f;
            f0 = float3(0.055f);
            if (hit.aux > 0.5f) {
                float dFront = clamp(dot(p - vf_lamp_pos, vf_lamp_dir) / 0.068f, 0.0f, 1.0f);
                emissive = float3(0.55f, 0.30f, 0.12f) * mix(1.0f, 0.22f, dFront);
            }
            break;
        }
        case vf_mat_grey_ball: {
            // Calibrated matte 18% neutral grey VFX reference sphere (Oren-Nayar).
            albedo = float3(0.18f, 0.18f, 0.18f);
            rough = 0.90f;
            f0 = float3(0.012f);
            orenSigma = 0.30f;
            break;
        }
        case vf_mat_checker: {
            if (hit.aux > 0.5f) {
                albedo = vf_colorchecker_albedo(hit.uv, footprint);
                rough = 0.86f;
                f0 = float3(0.014f);
                orenSigma = 0.14f;
            } else {
                albedo = float3(0.020f, 0.021f, 0.023f);
                rough = 0.65f;
                f0 = float3(0.025f);
            }
            break;
        }
        case vf_mat_acoustic: {
            float2 ap = abs(float2(p.x - 0.85f, p.y - 1.85f));
            float border = min(0.62f - ap.x, 0.72f - ap.y);
            if (n.z > 0.5f && border > 0.030f) {
                // Vertical slatted dark-charcoal acoustic felt with subtle warm-charcoal ribs.
                float slat = 0.5f + 0.5f * cos((p.x - 0.85f) * (2.0f * vf_pi / 0.032f));
                float slatFade = 1.0f - smoothstep(0.008f, 0.028f, aa);
                float rib = mix(0.5f, smoothstep(0.22f, 0.68f, slat), slatFade);
                albedo = mix(float3(0.018f, 0.019f, 0.022f), float3(0.056f, 0.054f, 0.052f), rib);
                rough = 0.92f;
                f0 = float3(0.015f);
            } else {
                albedo = float3(0.024f, 0.025f, 0.028f);
                rough = 0.35f;
                f0 = float3(0.06f);
            }
            break;
        }
        case vf_mat_door: {
            albedo = float3(0.048f, 0.050f, 0.055f);
            rough = 0.52f;
            f0 = float3(0.04f);
            // Crisp recessed door-leaf gap & brushed-steel lever handle.
            float leafGap = min(min(p.x - vf_door_x0, vf_door_x1 - p.x), vf_door_y1 - p.y);
            albedo *= mix(0.25f, 1.0f, smoothstep(0.008f, 0.014f, leafGap));
            float dHandle = max(abs(p.x - 0.69f) - 0.065f, abs(p.y - 1.02f) - 0.011f);
            if (dHandle < 0.0f) {
                albedo = float3(0.32f, 0.33f, 0.35f);
                rough = 0.26f;
                f0 = float3(0.65f);
            }
            break;
        }
        default: { // vf_mat_rear_art
            float2 rp = float2(p.x + 0.95f, p.y - 1.83f);
            float border = min(0.65f - abs(rp.x), 0.51f - abs(rp.y));
            if (n.z < -0.5f && border > 0.028f) {
                float matEdge = min(0.54f - abs(rp.x), 0.40f - abs(rp.y));
                if (matEdge > 0.0f) {
                    // Minimalist monochrome architectural tonal study.
                    float band = smoothstep(-0.08f, 0.22f, rp.y + rp.x * 0.18f);
                    float disc = 1.0f - smoothstep(0.13f, 0.136f, length(rp - float2(-0.08f, 0.04f)));
                    float tone = mix(0.08f, 0.28f, band);
                    tone = mix(tone, 0.48f, disc * 0.65f);
                    albedo = float3(tone * 1.01f, tone, tone * 0.98f);
                } else {
                    albedo = float3(0.46f, 0.45f, 0.43f);
                }
                rough = 0.72f;
                f0 = float3(0.03f);
            } else {
                albedo = float3(0.024f, 0.025f, 0.028f);
                rough = 0.36f;
                f0 = float3(0.055f);
            }
            break;
        }
    }

    float3 sp = p + n * 0.0022f;
    float ao = vf_sim_ao(p, n);
    float3 diff = float3(0.0f);
    float3 spec = float3(0.0f);

    // 1. Angled 6500K directional daylight key projecting mullion-framed patches.
    {
        float ndl = max(dot(n, vf_sun_dir), 0.0f);
        if (ndl > 0.0f) {
            float winMask = vf_window_sun_mask(sp);
            if (winMask > 0.001f) {
                float sh = vf_sim_shadow(sp, vf_sun_dir, 6.5f, 18.0f, isPrimary);
                float3 sunCol = float3(0.95f, 1.00f, 1.12f) * (1.55f * winMask * sh);
                diff += sunCol * vf_oren_nayar(n, v, vf_sun_dir, orenSigma);
                spec += sunCol * vf_ggx_spec(n, v, vf_sun_dir, rough, f0);
            }
        }
    }

    // 2. Soft 6500K left-window sky-portal area light (cool Deakins daylight side).
    {
        float3 wp = float3(-3.40f, 1.92f, clamp(p.z * 0.45f + 0.15f, -2.0f, 0.65f));
        float3 toW = wp - sp;
        float dist = max(length(toW), 0.25f);
        float3 lw = toW / dist;
        float wrap = clamp((dot(n, lw) + 0.22f) / 1.22f, 0.0f, 1.0f);
        if (wrap > 0.001f) {
            float atten = 1.0f / (0.65f + 0.085f * dist * dist);
            float sh = isPrimary
                ? mix(0.35f, 1.0f, vf_sim_shadow(sp, lw, dist - 0.05f, 5.5f, true))
                : 1.0f;
            float3 skyKey = float3(0.84f, 0.96f, 1.16f) * (1.25f * atten * sh);
            float on = (orenSigma > 0.0f)
                ? mix(wrap * wrap, vf_oren_nayar(n, v, lw, orenSigma), 0.55f)
                : (wrap * wrap);
            diff += skyKey * on;
            spec += skyKey * vf_ggx_spec(n, v, lw, max(rough, 0.30f), f0) * 0.45f;
        }
    }

    // 3. Soft 6500K back-left-window sky-portal fill/rim.
    {
        float3 wp = float3(-1.65f, 1.90f, -3.60f);
        float3 toW = wp - sp;
        float dist = max(length(toW), 0.25f);
        float3 lw = toW / dist;
        float wrap = clamp((dot(n, lw) + 0.18f) / 1.18f, 0.0f, 1.0f);
        if (wrap > 0.001f && p.z > -3.58f) {
            float atten = 1.0f / (0.80f + 0.11f * dist * dist);
            float3 backSky = float3(0.82f, 0.95f, 1.18f) * (0.72f * atten);
            diff += backSky * (wrap * wrap);
        }
    }

    // 4. Warm 3000K practical tungsten cinema lamp on the right C-stand.
    {
        float3 lp = vf_lamp_pos + vf_lamp_dir * 0.02f;
        float3 toL = lp - sp;
        float dist = max(length(toL), 0.12f);
        float3 ll = toL / dist;
        float spot = smoothstep(0.18f, 0.82f, dot(-ll, vf_lamp_dir));
        float ndl = max(dot(n, ll), 0.0f);
        if (spot > 0.001f && ndl > 0.0f) {
            float atten = spot / (0.48f + dist * dist);
            float sh = vf_sim_shadow(sp, ll, max(dist - 0.08f, 0.02f), 9.5f, isPrimary);
            float3 warmCol = float3(1.38f, 0.82f, 0.38f) * (1.42f * atten * sh);
            diff += warmCol * vf_oren_nayar(n, v, ll, orenSigma);
            spec += warmCol * vf_ggx_spec(n, v, ll, max(rough, 0.18f), f0);
        }
    }

    // 5. Subtle warm-neutral studio ceiling practical & front-room bounce (keeps ColorChecker & PiP true).
    {
        float3 tp = float3(0.0f, 3.02f, 1.65f);
        float3 toT = tp - sp;
        float dist = max(length(toT), 0.3f);
        float3 lt = toT / dist;
        float ndl = max(dot(n, lt), 0.0f);
        if (ndl > 0.0f) {
            float atten = 1.0f / (1.4f + 0.18f * dist * dist);
            float3 tubeCol = float3(1.04f, 0.96f, 0.86f) * (0.95f * atten);
            diff += tubeCol * ndl;
            spec += tubeCol * vf_ggx_spec(n, v, lt, max(rough, 0.28f), f0) * 0.5f;
        }

        // Gentle front-room daylight/wall bounce so front-facing ColorChecker & sphere fronts read cleanly.
        float3 lBounce = float3(0.18f, 0.38f, 0.907f);
        float nb = max(dot(n, lBounce), 0.0f);
        diff += float3(1.02f, 0.98f, 0.94f) * (0.34f * nb * ao);
    }

    // 6. Hemisphere architectural bounce ambient (cool-neutral ceiling vs warm-dark floor).
    {
        float hemi = clamp(n.y * 0.5f + 0.5f, 0.0f, 1.0f);
        float3 amb = mix(float3(0.075f, 0.068f, 0.060f), float3(0.145f, 0.160f, 0.188f), hemi);
        // Subtle warm bounce on right-facing surfaces from the tungsten-lit right side of the loft.
        amb += float3(0.045f, 0.026f, 0.012f) * max(n.x, 0.0f);
        diff += amb * ao;
    }

    // 7. Analytical blurred window-sheen reflection on honed concrete floor, smoked oak & sill.
    if (wantsSheen) {
        float3 reflDir = reflect(rd, n);
        float ndv = max(dot(n, v), 0.0f);
        float3 fRough = f0 + (max(float3(1.0f - rough), f0) - f0) * vf_pow5(1.0f - ndv);
        float3 sheen = vf_eval_window_sheen(sp, reflDir, rough);
        if (isPrimary && vf_max3(sheen) > 0.005f) {
            float occ = vf_sphere_soft_shadow(sp, reflDir, vf_chrome_pos, vf_sphere_r, 4.0f, 5.0f);
            occ = min(occ, vf_sphere_soft_shadow(sp, reflDir, vf_grey_pos, vf_sphere_r, 4.0f, 5.0f));
            if (p.y < 0.70f) {
                float3 rInv = vf_safe_inv_dir(reflDir);
                occ = min(occ, vf_aabb_soft_shadow(sp, reflDir, rInv, float3(0.0f, 0.39f, -0.55f),
                                                   float3(0.62f, 0.39f, 0.30f), 6.0f, 5.0f, true));
            }
            sheen *= mix(0.15f, 1.0f, occ);
        }
        // Subtle warm-lamp glossy tail on the floor/table.
        float3 toL = vf_safe_norm(vf_lamp_pos - sp, float3(0.0f, 1.0f, 0.0f));
        float lampTail = vf_pow_pos(max(dot(reflDir, toL), 0.0f), mix(42.0f, 10.0f, rough));
        sheen += float3(1.30f, 0.76f, 0.34f) * (lampTail * 0.85f);
        spec += sheen * fRough * mix(0.95f, 0.38f, rough) * ao;
    }

    // Energy-conserving dielectric diffuse scale.
    float3 kd = float3(1.0f) - f0;
    return emissive + albedo * kd * diff + spec;
}

static inline float3 vf_apply_bt709_to_target(float3 lin709, constant vf_SimUniforms &s) {
    if (dot(s.bt709ToTargetRow0.xyz, s.bt709ToTargetRow0.xyz) > 1e-6f) {
        return vf_mul3x3_rows(s.bt709ToTargetRow0.xyz,
                              s.bt709ToTargetRow1.xyz,
                              s.bt709ToTargetRow2.xyz,
                              lin709);
    }
    return lin709;
}

fragment float4 vf_sim_fragment(vf_VertexOut in [[stage_in]], constant vf_SimUniforms &s [[buffer(0)]]) {
    float width = max(s.viewport.x, 1.0f);
    float height = max(s.viewport.y, 1.0f);
    float aspect = (s.viewport.z > 0.05f && vf_is_finite(s.viewport.z)) ? s.viewport.z : (width / height);
    float rawFov = s.viewport.w;
    float fovY = (rawFov > 0.05f && vf_is_finite(rawFov))
        ? clamp(rawFov, 0.12f, 2.25f)
        : (aspect < 1.0f ? 1.22f : 0.79f);

    uint colorSpace = s.modeFlags.x;
    uint sceneMode = s.modeFlags.y;
    bool isFront = (s.modeFlags.z != 0u);
    bool isSecondary = (s.modeFlags.w != 0u);
    bool reduceMotion = (s.extraFlags.x != 0u);
    bool isScanning = (s.extraFlags.y != 0u);
    float time = reduceMotion ? 0.0f : s.timing.x;

    // Camera framing per mode.
    float3 ro = float3(0.06f, 1.22f, 1.05f);
    float3 target = float3(-0.02f, 1.02f, -0.55f);
    float yawOff = 0.0f;
    float pitchOff = 0.0f;
    float roll = 0.0f;

    if (isSecondary) {
        // Reverse wide-angle PiP view showing ceiling beams, suspended tubes, doorway & console.
        ro = float3(-0.15f, 1.38f, -0.15f);
        target = float3(0.20f, 1.55f, 3.60f);
    } else if (isFront) {
        ro = float3(-0.08f, 1.14f, 0.72f);
        target = float3(0.00f, 0.99f, -0.52f);
    } else if (sceneMode == 2u) { // Scan: Object (tighter elevated orbit-like framing)
        float orbit = reduceMotion ? 0.16f : (0.16f + sin(time * 0.32f) * 0.14f);
        float3 pivot = float3(-0.02f, 0.96f, -0.50f);
        ro = pivot + float3(sin(orbit) * 1.08f, 0.38f, cos(orbit) * 1.08f);
        target = pivot;
    } else if (sceneMode == 3u) { // Scan: Room (wider pulled-back framing)
        ro = float3(0.18f, 1.42f, 1.85f);
        target = float3(-0.08f, 1.12f, -0.80f);
    } else if (sceneMode == 4u) { // HDRI / probe mode (yaw/pitch driven by probeAngles)
        ro = float3(0.06f, 1.24f, 0.98f);
        target = float3(-0.02f, 1.04f, -0.55f);
        yawOff = -s.probeAngles.x * (vf_pi / 180.0f);
        pitchOff = s.probeAngles.y * (vf_pi / 180.0f);
    }

    // Subtle organic handheld breathing (strictly zero when reduceMotion is active).
    if (!reduceMotion) {
        float amp = isSecondary ? 0.5f : 1.0f;
        ro += amp * float3(
            sin(time * 0.63f) * 0.0042f + sin(time * 1.37f) * 0.0016f,
            cos(time * 0.51f) * 0.0035f + sin(time * 1.19f) * 0.0013f,
            sin(time * 0.39f) * 0.0024f
        );
        yawOff += amp * (sin(time * 0.47f) * 0.0030f + sin(time * 1.09f) * 0.0010f);
        pitchOff += amp * (cos(time * 0.58f) * 0.0024f + cos(time * 1.27f) * 0.0008f);
        roll = amp * sin(time * 0.41f) * 0.0020f;
    }

    // Construct orthonormal camera basis with yaw/pitch/roll.
    float3 baseFwd = vf_safe_norm(target - ro, float3(0.0f, 0.0f, -1.0f));
    float basePitch = asin(clamp(baseFwd.y, -0.99f, 0.99f));
    float baseYaw = atan2(baseFwd.x, -baseFwd.z);
    float yaw = baseYaw - yawOff;
    float pitch = clamp(basePitch + pitchOff, -1.36f, 1.36f);
    float cp = cos(pitch);
    float3 fwd = float3(sin(yaw) * cp, sin(pitch), -cos(yaw) * cp);
    float3 right0 = vf_safe_norm(cross(fwd, float3(0.0f, 1.0f, 0.0f)), float3(1.0f, 0.0f, 0.0f));
    float3 up0 = cross(right0, fwd);
    float cr = cos(roll);
    float sr = sin(roll);
    float3 right = right0 * cr + up0 * sr;
    float3 up = -right0 * sr + up0 * cr;

    float tanHalfY = tan(fovY * 0.5f);
    float2 ndc = float2(in.uv.x * 2.0f - 1.0f, 1.0f - in.uv.y * 2.0f);
    float3 rd = vf_safe_norm(fwd + right * (ndc.x * aspect * tanHalfY) + up * (ndc.y * tanHalfY), fwd);
    float pixelAngle = (2.0f * tanHalfY) / height;

    // Primary analytical ray trace.
    vf_Hit hit = vf_sim_trace(ro, rd);
    // Compute world-space derivative in uniform control flow for crisp LiDAR wireframe AA.
    float worldFw = length(fwidth(hit.p));
    float ndv = max(dot(hit.n, -rd), 0.0f);
    float footprint = hit.t * pixelAngle / max(ndv, 0.28f);

    bool isSky = false;
    float3 col = float3(0.0f);

    if (hit.mat == vf_mat_chrome) {
        // True 1-bounce analytical mirror reflection (no recursion).
        float3 reflDir = vf_safe_norm(reflect(rd, hit.n), hit.n);
        float3 reflRo = hit.p + hit.n * 0.0018f;
        vf_Hit rHit = vf_sim_trace(reflRo, reflDir);
        float rFoot = (hit.t * pixelAngle) * (1.0f + rHit.t * 4.2f);
        bool rSky = false;
        float3 reflCol = vf_sim_shade_surface(rHit, reflDir, rFoot, false, rSky);
        float3 f0 = float3(0.918f, 0.922f, 0.930f);
        float3 fres = f0 + (1.0f - f0) * vf_pow5(1.0f - ndv);
        col = reflCol * fres;
    } else {
        col = vf_sim_shade_surface(hit, rd, footprint, true, isSky);
    }

    // Subtle warmer tone on front camera, plus exposure & white balance from Swift.
    if (isFront && !isSecondary) {
        col *= float3(1.025f, 1.000f, 0.972f);
    }
    col *= max(s.timing.y, 0.0f);
    col *= max(s.wbScale.xyz, float3(0.0f));

    // Optional restrained, crisp world-space LiDAR triangulation wireframe (Scan mode).
    if (s.timing.z > 0.5f && !isSky && hit.t < 6.8f) {
        float wireStrength = clamp(s.timing.z, 0.0f, 1.0f);
        float3 an = abs(hit.n);
        float2 triUV = (an.y >= an.x && an.y >= an.z) ? hit.p.xz : ((an.x >= an.z) ? hit.p.zy : hit.p.xy);
        float cell = (sceneMode == 2u) ? 0.065f : 0.145f;
        float2 q = triUV / cell;
        float2 g = float2(q.x - q.y * 0.57735027f, q.y * 1.15470054f);
        float2 f = fract(g);
        float d0 = min(f.x, 1.0f - f.x);
        float d1 = min(f.y, 1.0f - f.y);
        float fs = fract(f.x + f.y);
        float d2 = min(fs, 1.0f - fs);
        float edgeDist = min(d0, min(d1, d2)) * 0.8660254f * cell;

        float safeFw = (worldFw < cell * 0.45f) ? worldFw : footprint;
        float lw = clamp(max(safeFw * 0.65f, footprint * 0.75f), 0.0007f, cell * 0.22f);
        float wire = 1.0f - smoothstep(lw * 0.40f, lw * 1.35f, edgeDist);
        // Subtle vertex node dots where two lattice edges intersect.
        float secondMin = max(min(d0, d1), min(max(d0, d1), d2)) * 0.8660254f * cell;
        float node = 1.0f - smoothstep(lw * 0.8f, lw * 2.1f, secondMin);
        float moireFade = 1.0f - smoothstep(cell * 0.10f, cell * 0.21f, lw);
        float distFade = 1.0f - smoothstep(4.6f, 6.8f, hit.t);

        // Confidence: high on close front-facing matte surfaces; lower on far, glancing, or chrome.
        float conf = (1.0f - smoothstep(2.4f, 5.2f, hit.t)) * smoothstep(0.14f, 0.48f, ndv);
        if (hit.mat == vf_mat_chrome) {
            conf *= 0.35f;
        }
        float3 highCol = float3(0.46f, 0.86f, 0.68f);
        float3 lowCol = float3(0.92f, 0.56f, 0.14f);
        float3 wireCol = mix(lowCol, highCol, conf);

        float pulse = 0.0f;
        if (!reduceMotion) {
            float wave = 0.5f + 0.5f * sin(hit.t * 2.6f - time * (isScanning ? 3.2f : 1.9f));
            pulse = vf_pow_pos(wave, 5.0f) * (isScanning ? 1.0f : 0.55f);
        }
        float lineAlpha = (wire * (0.24f + 0.24f * pulse) + node * 0.18f) * moireFade * distFade * wireStrength;
        float fillAlpha = (0.025f + 0.035f * pulse) * distFade * wireStrength;
        col = mix(col, wireCol * 0.65f, clamp(fillAlpha, 0.0f, 0.12f));
        col = mix(col, wireCol * (0.95f + 0.35f * pulse), clamp(lineAlpha, 0.0f, 0.58f));
    }

    // Subtle fine photographic sensor grain (disabled when reduceMotion is active).
    if (!reduceMotion) {
        float seed = (s.extraFlags.z > 0u) ? float(s.extraFlags.z & 1023u) : floor(s.timing.x * 30.0f);
        float grain = vf_hash21(in.position.xy + float2(seed * 17.3f, seed * 31.7f)) - 0.5f;
        col = max(col + grain * 0.0032f * sqrt(max(col, float3(0.01f))), float3(0.0f));
    }

    // Encode scene-linear BT.709 into the active camera color space.
    float3 enc = col;
    switch (colorSpace) {
        case 0u: // Apple Log (BT.2020)
        case 1u: { // Apple Log 2 (Apple Wide Gamut)
            float3 linT = vf_apply_bt709_to_target(col, s);
            enc = vf_linear_to_apple_log(linT);
            break;
        }
        case 2u: { // HLG (BT.2020) — round-trips 0.18 grey cleanly via 6e7ec2f inverse OOTF, 4.0 -> ~0.99 HLG
            float3 linT = max(vf_apply_bt709_to_target(col, s), float3(0.0f));
            float yd = max(dot(linT, vf_luma2020), 0.0f);
            float3 d = linT * (1.15f / (1.0f + 0.95f * yd));
            float yD = max(dot(d, vf_luma2020), 1e-6f);
            float3 e = d * pow(yD, 0.2f);
            enc = vf_scene_linear_to_hlg(e);
            break;
        }
        case 3u: { // PQ (BT.2020)
            float3 linT = max(vf_apply_bt709_to_target(col, s), float3(0.0f));
            enc = vf_linear_to_pq(linT * (203.0f / 10000.0f));
            break;
        }
        case 4u: { // P3-D65
            float3 linT = vf_apply_bt709_to_target(col, s);
            enc = vf_linear_to_srgb(vf_apply_apple_rec709_linear(linT));
            break;
        }
        case 6u: { // Linear BT.709
            enc = max(col, float3(0.0f));
            break;
        }
        default: { // 5 = Rec.709
            enc = vf_linear_to_rec709(vf_apply_apple_rec709_linear(col));
            break;
        }
    }

    enc = select(float3(0.0f), clamp(enc, float3(-0.5f), float3(64.0f)), vf_is_finite(enc));
    float outDepth = (isSky || !vf_is_finite(hit.t)) ? 20.0f : clamp(hit.t, 0.2f, 20.0f);
    return float4(enc, outDepth);
}

// ============================================================================
// MARK: - Live / Simulated Viewfinder Fragment Shader (vf_fragment)
// ============================================================================

static inline uint vf_rotation_steps(uint deg) {
    if (deg >= 45u) {
        return ((deg + 45u) / 90u) & 3u;
    }
    return deg & 3u;
}

static inline float2 vf_upright_to_raw(float2 q, uint rotSteps) {
    switch (rotSteps & 3u) {
        case 1u: return float2(q.y, 1.0f - q.x);        // 90 deg CW
        case 2u: return float2(1.0f - q.x, 1.0f - q.y); // 180 deg CW
        case 3u: return float2(1.0f - q.y, q.x);        // 270 deg CW
        default: return q;                              // 0 deg
    }
}

// Fast display-contrast luma for 3x3 Sobel focus peaking (pops cleanly even in flat Log/Raw).
static inline float vf_sample_contrast_luma(float2 q,
                                            uint rotSteps,
                                            uint inputKind,
                                            uint space,
                                            float4 ycbcrScaleOffset,
                                            texture2d<float> tex0) {
    float2 ruv = vf_upright_to_raw(q, rotSteps);
    float y = 0.0f;
    if (inputKind == 0u) {
        float ys = tex0.sample(vf_linear_sampler, ruv).r;
        y = (ys * ycbcrScaleOffset.x - ycbcrScaleOffset.y) / max(ycbcrScaleOffset.z, 1e-6f);
    } else {
        float3 rgb = tex0.sample(vf_linear_sampler, ruv).rgb;
        y = dot(rgb, vf_luma709);
    }
    switch (space) {
        case 0u:
        case 1u: {
            float lin = max(vf_apple_log_to_linear_1(y), 0.0f);
            return vf_linear_to_rec709_1(vf_apple_tone(lin));
        }
        case 2u: {
            float e = vf_hlg_to_scene_linear_1(y);
            return vf_linear_to_rec709_1(vf_pow_pos(e, 1.0f / 1.2f));
        }
        case 3u: {
            float lin = vf_pq_to_linear_1(y) * (10000.0f / 203.0f);
            return vf_linear_to_rec709_1(vf_apple_tone(lin));
        }
        case 6u:
            return vf_linear_to_rec709_1(clamp(y, 0.0f, 1.0f));
        default:
            return clamp(y, 0.0f, 1.0f);
    }
}

// 4-tap bilinear depth fetch that excludes invalid/zero/NaN hole texels so upscaled
// depth boundaries do not sweep through 0.5 m / 1.0 m and draw spurious contour rings.
static inline float vf_sample_depth_valid(texture2d<float> depthTex, float2 uv) {
    uint w = depthTex.get_width();
    uint h = depthTex.get_height();
    if (w == 0u || h == 0u) {
        return 0.0f;
    }
    float2 coord = clamp(uv, float2(0.0f), float2(1.0f)) * float2(float(w), float(h)) - 0.5f;
    float2 base = floor(coord);
    float2 f = coord - base;
    int maxX = int(w) - 1;
    int maxY = int(h) - 1;
    uint x0 = uint(clamp(int(base.x), 0, maxX));
    uint y0 = uint(clamp(int(base.y), 0, maxY));
    uint x1 = uint(clamp(int(base.x) + 1, 0, maxX));
    uint y1 = uint(clamp(int(base.y) + 1, 0, maxY));

    float d00 = depthTex.read(uint2(x0, y0)).r;
    float d10 = depthTex.read(uint2(x1, y0)).r;
    float d01 = depthTex.read(uint2(x0, y1)).r;
    float d11 = depthTex.read(uint2(x1, y1)).r;

    float w00 = (1.0f - f.x) * (1.0f - f.y);
    float w10 = f.x * (1.0f - f.y);
    float w01 = (1.0f - f.x) * f.y;
    float w11 = f.x * f.y;

    float dSum = 0.0f;
    float wSum = 0.0f;
    if (vf_is_finite(d00) && d00 > 0.05f) { dSum += d00 * w00; wSum += w00; }
    if (vf_is_finite(d10) && d10 > 0.05f) { dSum += d10 * w10; wSum += w10; }
    if (vf_is_finite(d01) && d01 > 0.05f) { dSum += d01 * w01; wSum += w01; }
    if (vf_is_finite(d11) && d11 > 0.05f) { dSum += d11 * w11; wSum += w11; }

    return (wSum >= 0.5f) ? (dSum / wSum) : 0.0f;
}

// 10-threshold IRE false-color ramp on post-LUT display luma (with 15% luma modulation in grey bands).
static inline float3 vf_false_color(float ire) {
    if (ire <= 0.02f) {
        return float3(0.48f, 0.17f, 0.75f); // Purple (crushed black)
    }
    if (ire < 0.10f) {
        return float3(0.15f, 0.39f, 0.92f); // Blue (near black)
    }
    if (ire < 0.22f) {
        return float3(mix(0.16f, ire, 0.15f)); // Dark grey
    }
    if (ire < 0.40f) {
        return float3(mix(0.30f, ire, 0.15f)); // Mid-dark grey
    }
    if (ire < 0.46f) {
        return float3(0.13f, 0.77f, 0.37f); // Green (18% middle grey)
    }
    if (ire < 0.52f) {
        return float3(mix(0.48f, ire, 0.15f)); // Mid grey
    }
    if (ire < 0.60f) {
        return float3(0.96f, 0.45f, 0.71f); // Pink (skin tone)
    }
    if (ire < 0.78f) {
        return float3(mix(0.68f, ire, 0.15f)); // Light grey
    }
    if (ire < 0.88f) {
        return float3(mix(0.82f, ire, 0.15f)); // Pale grey
    }
    if (ire < 0.96f) {
        return float3(0.98f, 0.80f, 0.08f); // Yellow (near clip)
    }
    return float3(1.00f, 0.23f, 0.19f); // Red (clipped)
}

static inline float3 vf_peaking_color(uint idx) {
    switch (idx) {
        case 1u: return float3(1.0000f, 0.2706f, 0.2275f); // #FF453A red
        case 2u: return float3(0.3922f, 0.8235f, 1.0000f); // #64D2FF cyan
        case 3u: return float3(0.9490f, 0.9490f, 0.9373f); // #F2F2EF white
        default: return float3(0.1882f, 0.8196f, 0.3451f); // #30D158 green
    }
}

fragment float4 vf_fragment(vf_VertexOut in [[stage_in]],
                            texture2d<float> tex0 [[texture(0)]],
                            texture2d<float> tex1 [[texture(1)]],
                            texture3d<half> lut3D [[texture(2)]],
                            texture2d<half> lut1D [[texture(3)]],
                            texture2d<float> depthTex [[texture(4)]],
                            texture2d<uint> confTex [[texture(5)]],
                            constant vf_Uniforms &u [[buffer(0)]]) {
    // Compute screen-space UV derivatives unconditionally in uniform control flow.
    float2 uvFw = float2(fwidth(in.uv.x), fwidth(in.uv.y));

    if (is_null_texture(tex0)) {
        return float4(0.0f, 0.0f, 0.0f, 1.0f);
    }

    uint inputKind = u.formatFlags.x;
    uint space = u.formatFlags.y;
    uint look = u.formatFlags.z;
    uint lutKind = u.formatFlags.w;

    uint rotSteps = vf_rotation_steps(u.transformFlags.x);
    bool isMirrored = (u.transformFlags.y != 0u);
    bool cleanOnly = (u.transformFlags.z != 0u);
    bool reduceMotion = (u.transformFlags.w != 0u);

    float2 texSize = float2(float(max(tex0.get_width(), 1u)), float(max(tex0.get_height(), 1u)));
    float2 uprightTexSize = ((rotSteps & 1u) != 0u) ? texSize.yx : texSize;

    float2 q = float2(isMirrored ? (1.0f - in.uv.x) : in.uv.x, in.uv.y);
    float2 rawUV = vf_upright_to_raw(q, rotSteps);

    float3 encodedRGB = float3(0.0f);
    float simDepth = 0.0f;

    if (inputKind == 0u && !is_null_texture(tex1)) {
        float2 texelsPerPx = uvFw * uprightTexSize;
        bool isMinifying = max(texelsPerPx.x, texelsPerPx.y) > 1.25f;
        float ySample = 0.0f;
        float2 cSample = float2(0.0f);
        float2 cOff = u.chromaOffset.xy;

        if (!cleanOnly && isMinifying) {
            // 4-tap box downsample when minifying (e.g. 4K live sensor -> viewfinder).
            float2 d = min(uvFw * 0.25f, float2(0.008f));
            for (int i = 0; i < 4; ++i) {
                float2 sgn = float2((i & 1) != 0 ? 1.0f : -1.0f, (i & 2) != 0 ? 1.0f : -1.0f);
                float2 at = vf_upright_to_raw(q + d * sgn, rotSteps);
                ySample += tex0.sample(vf_linear_sampler, at).r * 0.25f;
                cSample += tex1.sample(vf_linear_sampler, at + cOff).rg * 0.25f;
            }
        } else {
            ySample = tex0.sample(vf_linear_sampler, rawUV).r;
            cSample = tex1.sample(vf_linear_sampler, rawUV + cOff).rg;
        }

        float yNorm = (ySample * u.ycbcrScaleOffset.x - u.ycbcrScaleOffset.y) / max(u.ycbcrScaleOffset.z, 1e-6f);
        float2 cNorm = (cSample * u.ycbcrScaleOffset.x - u.ycbcrScaleOffset.w) / max(u.ycbcrChroma.x, 1e-6f);
        float kr = u.ycbcrChroma.y;
        float kb = u.ycbcrChroma.z;
        float kg = max(1.0f - kr - kb, 1e-6f);
        float r = yNorm + 2.0f * (1.0f - kr) * cNorm.y;
        float b = yNorm + 2.0f * (1.0f - kb) * cNorm.x;
        float g = (yNorm - kr * r - kb * b) / kg;
        encodedRGB = float3(r, g, b);
    } else {
        float4 s0 = tex0.sample(vf_linear_sampler, rawUV);
        encodedRGB = s0.rgb;
        simDepth = s0.a;
    }

    float3 baseDisplay = vf_decode_to_display(encodedRGB, space, look, lutKind, u.miscFlags.y,
                                              u.miscFlags.w != 0u,
                                              u.lutDomainMin.xyz, u.lutDomainMax.xyz, lut3D, lut1D);
    baseDisplay = select(float3(0.0f), clamp(baseDisplay, float3(0.0f), float3(1.0f)), vf_is_finite(baseDisplay));

    if (cleanOnly) {
        return float4(baseDisplay, 1.0f);
    }

    float baseLuma = clamp(dot(baseDisplay, vf_luma709), 0.0f, 1.0f);
    float3 outRGB = baseDisplay;

    bool useFalseColor = (u.overlayFlags.x != 0u);
    bool useZebras = (u.overlayFlags.y != 0u);
    bool zebraRGB = (u.overlayFlags.z != 0u);
    bool usePeaking = (u.overlayFlags.w != 0u);

    // 1. False Color (evaluated strictly on clean post-LUT display luma).
    if (useFalseColor) {
        outRGB = vf_false_color(baseLuma);
    }

    // 2. Live Depth / Confidence overlay + crisp AA 0.5 m / 1.0 m metric contours.
    bool showConf = (u.depthFlags.x != 0u);
    bool hasDepthTex = (u.depthFlags.y != 0u) && !is_null_texture(depthTex);
    bool hasConfTex = (u.depthFlags.z != 0u) && !is_null_texture(confTex);
    bool hasSimDepth = (u.depthFlags.w != 0u);

    if (showConf && (hasDepthTex || hasSimDepth)) {
        float2 depthUV = (u.miscFlags.z != 0u) ? q : rawUV;
        float depth = hasDepthTex ? vf_sample_depth_valid(depthTex, depthUV) : simDepth;
        // Uniform control flow (all branch conditions above are draw-call uniforms).
        float dFw = fwidth(depth);

        float maxMeters = u.overlayParams.w > 0.5f ? u.overlayParams.w : 5.0f;
        if (vf_is_finite(depth) && depth > 0.05f && depth < 15.0f) {
            const float3 colHigh = float3(0.19f, 0.82f, 0.42f);
            const float3 colMed  = float3(1.00f, 0.80f, 0.14f);
            const float3 colLow  = float3(1.00f, 0.45f, 0.24f);
            float3 confCol = colHigh;

            if (hasConfTex) {
                uint cw = confTex.get_width();
                uint ch = confTex.get_height();
                if (cw > 0u && ch > 0u) {
                    float2 fc = clamp(depthUV, float2(0.0f), float2(0.999999f)) * float2(float(cw), float(ch));
                    uint2 cc = min(uint2(fc), uint2(cw - 1u, ch - 1u));
                    uint cVal = confTex.read(cc).r;
                    confCol = (cVal >= 2u) ? colHigh : ((cVal == 1u) ? colMed : colLow);
                }
            } else {
                float tMed = smoothstep(3.05f, 3.35f, depth);
                float tLow = smoothstep(4.85f, 5.15f, depth);
                confCol = mix(mix(colHigh, colMed, tMed), colLow, tLow);
            }

            float rangeFade = 1.0f - smoothstep(maxMeters + 1.0f, maxMeters + 5.0f, depth);
            if (!useFalseColor) {
                outRGB = mix(outRGB, confCol, 0.15f * rangeFade);
            }

            // Crisp AA metric contour lines every 0.5 m (stronger every 1.0 m).
            float safeFw = vf_is_finite(dFw) ? max(dFw, 0.0f) : 1.0f;
            float edgeMask = 1.0f - smoothstep(0.14f, 0.35f, safeFw);
            float slopeMask = smoothstep(0.00025f, 0.0022f, safeFw);

            float pHalf = abs(fract(depth * 2.0f + 0.5f) - 0.5f);
            float wHalf = max(safeFw * 2.0f, 0.008f);
            float lineHalf = 1.0f - smoothstep(wHalf * 0.42f, wHalf * 1.35f, pHalf);

            float pOne = abs(fract(depth + 0.5f) - 0.5f);
            float wOne = max(safeFw, 0.0045f);
            float lineOne = 1.0f - smoothstep(wOne * 0.52f, wOne * 1.55f, pOne);

            float contour = max(lineHalf * 0.26f, lineOne * 0.50f) * edgeMask * slopeMask * rangeFade;
            float3 contourCol = mix(confCol, float3(0.95f, 0.95f, 0.94f), 0.45f + 0.30f * lineOne);
            outRGB = mix(outRGB, contourCol, contour);
        }
    }

    // 3. Zebras (AA diagonal stripes, pitch ~11 px, #FF453A tint on >= 0.99 hard clip).
    if (useZebras) {
        float thresh = clamp(u.overlayParams.x, 0.05f, 1.0f);
        float metric = zebraRGB ? vf_max3(baseDisplay) : baseLuma;
        float3 rawLumaW = (space == 0u || space == 2u || space == 3u) ? vf_luma2020 : vf_luma709;
        float rawPeak = zebraRGB ? vf_max3(encodedRGB) : dot(encodedRGB, rawLumaW);
        float zMask = smoothstep(max(0.0f, thresh - 0.008f), thresh, metric);
        float hardMask = smoothstep(0.986f, 0.995f, metric);
        bool isLogOrHDR = (space == 0u || space == 1u || space == 2u || space == 3u);
        if (look == 3u || isLogOrHDR) {
            float rawLo = (look == 3u) ? max(0.0f, thresh - 0.008f) : max(0.975f, thresh - 0.008f);
            float rawHi = (look == 3u) ? thresh : max(0.990f, thresh);
            float rawClip = smoothstep(rawLo, rawHi, rawPeak);
            zMask = max(zMask, rawClip);
            hardMask = max(hardMask, smoothstep(0.986f, 0.995f, rawPeak));
        }
        if (zMask > 0.001f) {
            const float pitch = 11.0f;
            float drift = reduceMotion ? 0.0f : (u.overlayParams.z * 18.0f);
            float phase = fract((in.position.x + in.position.y - drift) / pitch);
            float tri = abs(phase - 0.5f) * 2.0f;
            float stripe = smoothstep(0.39f, 0.61f, tri);

            float3 darkStripe = mix(float3(0.06f, 0.06f, 0.07f), float3(0.16f, 0.03f, 0.03f), hardMask);
            float3 lightStripe = mix(float3(0.96f, 0.96f, 0.95f), float3(1.00f, 0.2706f, 0.2275f), hardMask * 0.78f);
            float3 stripeCol = mix(darkStripe, lightStripe, stripe);
            outRGB = mix(outRGB, stripeCol, 0.58f * zMask);
        }
    }

    // 4. Focus Peaking (3x3 Sobel on display-contrast luma).
    if (usePeaking) {
        float2 invTex = 1.0f / uprightTexSize;
        float2 stepUV = clamp(max(uvFw * 0.90f, invTex), invTex, max(invTex * 3.0f, invTex));

        float tl = vf_sample_contrast_luma(q + float2(-stepUV.x, -stepUV.y), rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);
        float tc = vf_sample_contrast_luma(q + float2( 0.0f,     -stepUV.y), rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);
        float tr = vf_sample_contrast_luma(q + float2( stepUV.x, -stepUV.y), rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);
        float ml = vf_sample_contrast_luma(q + float2(-stepUV.x,  0.0f),     rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);
        float mr = vf_sample_contrast_luma(q + float2( stepUV.x,  0.0f),     rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);
        float bl = vf_sample_contrast_luma(q + float2(-stepUV.x,  stepUV.y), rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);
        float bc = vf_sample_contrast_luma(q + float2( 0.0f,      stepUV.y), rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);
        float br = vf_sample_contrast_luma(q + float2( stepUV.x,  stepUV.y), rotSteps, inputKind, space, u.ycbcrScaleOffset, tex0);

        float gx = (tr + 2.0f * mr + br) - (tl + 2.0f * ml + bl);
        float gy = (bl + 2.0f * bc + br) - (tl + 2.0f * tc + tr);
        float mag = sqrt(max(gx * gx + gy * gy, 0.0f)) * 0.25f;

        float sNorm = clamp((u.overlayParams.y - 0.1f) / 0.9f, 0.0f, 1.0f);
        float pThresh = mix(0.38f, 0.08f, sNorm);
        float pAlpha = smoothstep(pThresh * 0.78f, pThresh * 1.45f, mag) * 0.92f;
        outRGB = mix(outRGB, vf_peaking_color(u.miscFlags.x), pAlpha);
    }

    // 5. Interleaved-gradient-noise 8-bit dither to eliminate banding on smooth gradients.
    float ign = fract(52.9829189f * fract(dot(in.position.xy, float2(0.06711056f, 0.00583715f)))) - 0.5f;
    outRGB = clamp(outRGB + ign / 255.0f, float3(0.0f), float3(1.0f));
    return float4(outRGB, 1.0f);
}
