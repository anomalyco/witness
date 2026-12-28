#include <metal_stdlib>
using namespace metal;

// All file-scope symbols in this file are strictly prefixed `dev_` so they
// never collide with viewfinder and overlay shaders (`vf_*`, `scope_*`, `space_*`, `ride_*`,
// `onb_*`) inside `default.metallib`.

enum dev_ColorSpace : uint {
    dev_space_apple_log   = 0u,
    dev_space_apple_log_2 = 1u,
    dev_space_hlg_bt2020  = 2u,
    dev_space_pq_bt2020   = 3u,
    dev_space_p3_d65      = 4u,
    dev_space_rec709      = 5u,
    dev_space_linear      = 6u,
};

enum dev_Look : uint {
    dev_look_rec709     = 0u,
    dev_look_agx        = 1u,
    dev_look_agx_punchy = 2u,
    dev_look_raw        = 3u,
    dev_look_custom_lut = 4u,
};

enum dev_LUTKind : uint {
    dev_lut_none = 0u,
    dev_lut_1d   = 1u,
    dev_lut_3d   = 2u,
};

enum dev_ChromaSiting : uint {
    dev_siting_left     = 0u,
    dev_siting_top_left = 1u,
    dev_siting_center   = 2u,
    dev_siting_none     = 3u,
};

enum dev_Flags : uint {
    dev_flag_dither_8bit     = 1u << 0,
    dev_flag_dst_10bit       = 1u << 1,
    dev_flag_dst_float       = 1u << 2,
    dev_flag_linear_sample   = 1u << 3,
    dev_flag_linear_pri_p3   = 1u << 4,
    dev_flag_linear_pri_2020 = 1u << 5,
};

/// 16-byte-aligned uniform block mirrored by `VideoDeveloper.DevUniforms` (112 bytes).
struct dev_Uniforms {
    // x: srcScale (255 for 8-bit, 65535/256 for 10-bit MSB-aligned P010/P210)
    // y: srcYOffset (16 tv, 0 full)
    // z: srcYRange (219 tv, 255 or 255.75 full)
    // w: srcCRange (224 tv, 255 or 255.75 full)
    float4 srcRange;

    // x: kr, y: kb (YCbCr luma weights)
    // z: dstYOffset (16 tv, 0 full)
    // w: dstYRange (219 tv, 255 or 255.75 full)
    float4 matrixAndDstY;

    // x: dstCRange (224 tv, 255 or 255.75 full)
    // y: dstScale (255 for 8-bit, 65535/256 for 10-bit)
    // z: lutSize (N >= 2)
    // w: srcIsSRGBTransfer (1.0 if tagged sRGB, else 0.0)
    float4 dstAndLut;

    // xyz: LUT DOMAIN_MIN, w: unused
    float4 lutDomainMin;

    // xyz: LUT DOMAIN_MAX, w: unused
    float4 lutDomainMax;

    // x: dev_ColorSpace, y: dev_Look, z: CW quarter-turns (0..3), w: dev_LUTKind
    uint4 mode;

    // x: dev_ChromaSiting, y: srcIs422, z: dstIs422, w: dev_Flags bitmask
    uint4 layout;
};

static_assert(sizeof(dev_Uniforms) == 112, "dev_Uniforms must be 112 bytes");

constexpr sampler dev_linear_sampler(coord::normalized, filter::linear, address::clamp_to_edge);
constexpr sampler dev_nearest_sampler(coord::normalized, filter::nearest, address::clamp_to_edge);

static constant float3 dev_luma_709  = float3(0.2126f, 0.7152f, 0.0722f);
static constant float3 dev_luma_2020 = float3(0.2627f, 0.6780f, 0.0593f);

// Apple Log / Apple Log 2 transfer curve constants (matches ColorScience.swift).
static constant float dev_log_r0    = -0.05641088f;
static constant float dev_log_rt    =  0.01f;
static constant float dev_log_c     = 47.28711236f;
static constant float dev_log_beta  =  0.00964052f;
static constant float dev_log_gamma =  0.08550479f;
static constant float dev_log_delta =  0.69336945f;
static constant float dev_log_pt    = dev_log_c * (dev_log_rt - dev_log_r0) * (dev_log_rt - dev_log_r0);

// ITU-R BT.2100 HLG constants (matches ColorScience.swift).
static constant float dev_hlg_a = 0.17883277f;
static constant float dev_hlg_b = 0.28466892f;
static constant float dev_hlg_c = 0.55991073f;

// SMPTE ST 2084 (ITU-R BT.2100 PQ) constants and BT.2408 SDR reference white (203 nits).
static constant float dev_pq_m1        = 0.1593017578125f; // 2610 / 16384
static constant float dev_pq_m2        = 78.84375f;        // 2523 / 4096 * 128
static constant float dev_pq_c1        = 0.8359375f;       // 3424 / 4096
static constant float dev_pq_c2        = 18.8515625f;      // 2413 / 4096 * 32
static constant float dev_pq_c3        = 18.6875f;         // 2392 / 4096 * 32
static constant float dev_pq_sdr_white = 203.0f;

// AgX log2 exposure range (matches ColorScience.applyAgX).
static constant float dev_agx_min_ev = -12.47393f;
static constant float dev_agx_max_ev =   4.026069f;

// Exact 3x3 D65 RGB->RGB matrices from ColorScience.swift, transposed into
// Metal's COLUMN-major `float3x3(col0, col1, col2)` constructor.

static constant float3x3 dev_bt2020_to_bt709 = float3x3(
    float3( 1.6604910f, -0.1245505f, -0.0181508f),
    float3(-0.5876411f,  1.1328999f, -0.1005789f),
    float3(-0.0728499f, -0.0083494f,  1.1187297f)
);

static constant float3x3 dev_awg_to_bt709 = float3x3(
    float3( 1.7072804f, -0.1250107f, -0.0436243f),
    float3(-0.5190199f,  1.3146624f, -0.1912144f),
    float3(-0.1882605f, -0.1896516f,  1.2348387f)
);

static constant float3x3 dev_p3_to_bt709 = float3x3(
    float3( 1.2249402f, -0.0420570f, -0.0196376f),
    float3(-0.2249402f,  1.0420570f, -0.0786360f),
    float3( 0.0000000f,  0.0000000f,  1.0982736f)
);

static constant float3x3 dev_agx_inset = float3x3(
    float3(0.842479062253094f,  0.0423282422610123f, 0.0423756549057051f),
    float3(0.0784335999999992f, 0.878468636469772f,  0.0784336f),
    float3(0.0792237451477643f, 0.0791661274605434f, 0.879142973793104f)
);

static constant float3x3 dev_agx_outset = float3x3(
    float3( 1.19687900512017f,   -0.0528968517574562f, -0.0529716355144438f),
    float3(-0.098020881148337f,   1.15190312990417f,   -0.0980434501171241f),
    float3(-0.0990297440797205f, -0.0989611768448433f,  1.15107367264116f)
);

// MARK: - Transfer Functions & Tone Mapping

static inline float3 dev_safe_pow(float3 x, float e) {
    return select(float3(0.0f), pow(max(x, 1e-20f), e), x > 0.0f);
}

/// Apple Log / Apple Log 2 signal -> scene-referred linear reflection (0.18 = 18% grey).
static inline float3 dev_from_apple_log(float3 v) {
    float3 p = min(v, 4.0f);
    float3 lo = sqrt(max(p, 0.0f) / dev_log_c) + dev_log_r0;
    float3 hi = exp2((p - dev_log_delta) / dev_log_gamma) - dev_log_beta;
    return select(lo, hi, p >= dev_log_pt);
}

/// ITU-R BT.2100 HLG inverse OETF into [0, 1] scene light.
/// Clamps negative video-range footroom and super-whites; no 1/0.265 boost (6e7ec2f).
static inline float3 dev_from_hlg(float3 v) {
    float3 p = clamp(v, 0.0f, 1.0f);
    float3 lo = (p * p) / 3.0f;
    float3 hi = (exp((p - dev_hlg_c) / dev_hlg_a) + dev_hlg_b) / 12.0f;
    return select(lo, hi, p > 0.5f);
}

/// ITU-R BT.2100 HLG -> linear BT.709 via luminance-preserving inverse OOTF (gamma 1.2 -> SDR, 6e7ec2f).
static inline float3 dev_hlg_to_linear_709(float3 v) {
    float3 e = dev_from_hlg(v);
    float ys = max(dot(e, dev_luma_2020), 1e-4f);
    return dev_bt2020_to_bt709 * (e * pow(ys, 1.0f / 1.2f - 1.0f));
}

/// SMPTE ST 2084 (PQ) EOTF -> linear display light normalized to BT.2408 203-nit SDR white.
static inline float3 dev_from_pq(float3 v) {
    float3 p = clamp(v, 0.0f, 1.0f);
    float3 pm = dev_safe_pow(p, 1.0f / dev_pq_m2);
    float3 num = max(pm - dev_pq_c1, 0.0f);
    float3 den = max(dev_pq_c2 - dev_pq_c3 * pm, 1e-6f);
    float3 nits = 10000.0f * dev_safe_pow(num / den, 1.0f / dev_pq_m1);
    return nits / dev_pq_sdr_white;
}

static inline float3 dev_linear_to_rec709(float3 x) {
    float3 v = saturate(x);
    float3 hi = 1.099f * dev_safe_pow(v, 0.45f) - 0.099f;
    return select(hi, 4.5f * v, v < 0.018f);
}

static inline float3 dev_rec709_to_linear(float3 x) {
    float3 v = saturate(x);
    float3 hi = dev_safe_pow((v + 0.099f) / 1.099f, 1.0f / 0.45f);
    return select(hi, v / 4.5f, v < 0.081f);
}

static inline float3 dev_srgb_to_linear(float3 x) {
    float3 v = saturate(x);
    float3 hi = dev_safe_pow((v + 0.055f) / 1.055f, 2.4f);
    return select(hi, v / 12.92f, v <= 0.04045f);
}

/// Verified v1 Apple Log -> Rec.709 tone curve.
static inline float dev_tone(float x) {
    return min(x * (3.53968f * x + 0.14854f) / (x * (3.36558f * x + 1.34773f) + 0.13676f), 1.0f);
}

/// Smoothly desaturates channels exceeding 1.0 toward neutral white without hue shift.
static inline float3 dev_desat_highlights(float3 o) {
    float m = max3(o.r, o.g, o.b);
    if (m > 1.0f) {
        float l = clamp(dot(o, dev_luma_709), 0.0f, 1.0f);
        o = l + (o - l) * saturate((1.0f - l) / max(m - l, 1e-6f));
    }
    return o;
}

static inline float3 dev_agx_contrast(float3 x) {
    float3 x2 = x * x;
    float3 x4 = x2 * x2;
    return 15.5f * x4 * x2
         - 40.14f * x4 * x
         + 31.96f * x4
         - 6.868f * x2 * x
         + 0.4298f * x2
         + 0.1191f * x
         - 0.00232f;
}

/// Matches ColorScience.applyAgX (linear BT.709 -> display-linear BT.709).
static inline float3 dev_apply_agx(float3 linearBT709, bool punchy) {
    float3 c = dev_agx_inset * max(linearBT709, 0.0f);
    c = max(c, 1e-10f);
    c = (log2(c) - dev_agx_min_ev) / (dev_agx_max_ev - dev_agx_min_ev);
    c = clamp(c, 0.0f, 1.0f);
    c = dev_agx_contrast(c);
    c = dev_agx_outset * c;
    c = max(c, 0.0f);
    c = dev_safe_pow(c, 2.2f);
    if (punchy) {
        c = dev_safe_pow(max(c, 0.0f), 1.25f);
        float luma = dot(c, dev_luma_709);
        c = luma + 1.2f * (c - luma);
    }
    return saturate(c);
}

static inline float3 dev_linear_input_to_709(float3 p, uint flags) {
    if ((flags & dev_flag_linear_pri_2020) != 0u) {
        return dev_bt2020_to_bt709 * p;
    }
    if ((flags & dev_flag_linear_pri_p3) != 0u) {
        return dev_p3_to_bt709 * p;
    }
    return p;
}

static inline float3 dev_to_linear_709(float3 p, constant dev_Uniforms &u) {
    bool isSRGB = u.dstAndLut.w > 0.5f;
    switch (u.mode.x) {
        case dev_space_apple_log:
            return dev_bt2020_to_bt709 * dev_from_apple_log(p);
        case dev_space_apple_log_2:
            return dev_awg_to_bt709 * dev_from_apple_log(p);
        case dev_space_hlg_bt2020:
            return dev_bt2020_to_bt709 * (dev_from_hlg(p) * 2.5f);
        case dev_space_pq_bt2020:
            return dev_bt2020_to_bt709 * dev_from_pq(p);
        case dev_space_p3_d65:
            return dev_p3_to_bt709 * (isSRGB ? dev_srgb_to_linear(p) : dev_rec709_to_linear(p));
        case dev_space_linear:
            return dev_linear_input_to_709(p, u.layout.w);
        case dev_space_rec709:
        default:
            return isSRGB ? dev_srgb_to_linear(p) : dev_rec709_to_linear(p);
    }
}

static inline float3 dev_sample_lut(
    float3 p,
    constant dev_Uniforms &u,
    texture3d<float, access::sample> lut3D,
    texture2d<float, access::sample> lut1D
) {
    float3 span = max(u.lutDomainMax.xyz - u.lutDomainMin.xyz, float3(1e-6f));
    float3 norm = saturate((p - u.lutDomainMin.xyz) / span);
    float n = max(u.dstAndLut.z, 2.0f);
    float3 tc = (norm * (n - 1.0f) + 0.5f) / n;
    if (u.mode.w == dev_lut_3d) {
        return saturate(lut3D.sample(dev_linear_sampler, tc).rgb);
    }
    float r = lut1D.sample(dev_linear_sampler, float2(tc.r, 0.5f)).r;
    float g = lut1D.sample(dev_linear_sampler, float2(tc.g, 0.5f)).g;
    float b = lut1D.sample(dev_linear_sampler, float2(tc.b, 0.5f)).b;
    return saturate(float3(r, g, b));
}

static inline float3 dev_apply_rec709_look(float3 p, constant dev_Uniforms &u) {
    switch (u.mode.x) {
        case dev_space_apple_log:
        case dev_space_apple_log_2: {
            float3 lin = dev_from_apple_log(p);
            float3 s = (u.mode.x == dev_space_apple_log_2)
                ? (dev_awg_to_bt709 * lin)
                : (dev_bt2020_to_bt709 * lin);
            float n = max(mix(max3(s.r, s.g, s.b), dot(s, dev_luma_709), 0.426f), 1e-6f);
            float3 o = s * (dev_tone(n) / n);
            float l = dot(o, dev_luma_709);
            o = l + (o - l) * 1.068f;
            return dev_linear_to_rec709(dev_desat_highlights(o));
        }
        case dev_space_hlg_bt2020: {
            // Preserve 6e7ec2f: inverse OOTF directly to Rec.709, no Apple Log tone lift.
            float3 o = dev_hlg_to_linear_709(p);
            return dev_linear_to_rec709(dev_desat_highlights(o));
        }
        case dev_space_pq_bt2020: {
            float3 s = dev_bt2020_to_bt709 * dev_from_pq(p);
            float n = max(mix(max3(s.r, s.g, s.b), dot(s, dev_luma_709), 0.5f), 1e-6f);
            // C1-continuous shoulder above 0.5 (101.5 nits) rolling smoothly toward 1.0.
            float nOut = (n <= 0.5f) ? n : (1.0f - 0.25f / n);
            float3 o = s * (nOut / n);
            return dev_linear_to_rec709(dev_desat_highlights(o));
        }
        case dev_space_p3_d65: {
            bool isSRGB = u.dstAndLut.w > 0.5f;
            float3 lin = isSRGB ? dev_srgb_to_linear(p) : dev_rec709_to_linear(p);
            float3 o = dev_p3_to_bt709 * lin;
            return dev_linear_to_rec709(dev_desat_highlights(o));
        }
        case dev_space_linear: {
            float3 o = dev_linear_input_to_709(p, u.layout.w);
            return dev_linear_to_rec709(dev_desat_highlights(o));
        }
        case dev_space_rec709:
        default:
            return (u.dstAndLut.w > 0.5f) ? dev_linear_to_rec709(dev_srgb_to_linear(p)) : saturate(p);
    }
}

static inline float3 dev_apply_look(
    float3 encodedRGB,
    constant dev_Uniforms &u,
    texture3d<float, access::sample> lut3D,
    texture2d<float, access::sample> lut1D
) {
    uint look = u.mode.y;
    if (look == dev_look_raw) {
        return saturate(encodedRGB);
    }
    if (look == dev_look_custom_lut && u.mode.w != dev_lut_none) {
        // Standard camera-log-to-709 `.cube` convention: apply directly to normalized encoded RGB.
        return dev_sample_lut(encodedRGB, u, lut3D, lut1D);
    }
    if (look == dev_look_agx || look == dev_look_agx_punchy) {
        float3 lin = dev_to_linear_709(encodedRGB, u);
        float3 disp = dev_apply_agx(lin, look == dev_look_agx_punchy);
        return dev_linear_to_rec709(disp);
    }
    return dev_apply_rec709_look(encodedRGB, u);
}

// MARK: - Sampling, Geometry & Encoding

/// Maps an upright normalized UV `q` (top-left origin) into the raw unrotated image
/// for `turn` clockwise 90-degree steps (0, 1, 2, 3).
static inline float2 dev_raw_uv(float2 q, uint turn) {
    switch (turn & 3u) {
        case 1u: return float2(q.y, 1.0f - q.x);
        case 2u: return float2(1.0f - q.x, 1.0f - q.y);
        case 3u: return float2(1.0f - q.y, q.x);
        default: return q;
    }
}

/// Adjusts a luma-plane normalized UV `q` to align with chroma sample centers
/// for `left`, `topLeft`, and `center` siting in 4:2:0 and 4:2:2 bi-planar layouts.
static inline float2 dev_chroma_uv(float2 q, float2 lumaSize, uint siting, uint is422) {
    float2 offset = float2(0.0f);
    if (siting == dev_siting_left || siting == dev_siting_top_left) {
        offset.x = 0.5f / max(lumaSize.x, 1.0f);
    }
    if (siting == dev_siting_top_left && is422 == 0u) {
        offset.y = 0.5f / max(lumaSize.y, 1.0f);
    }
    return q + offset;
}

static inline float3 dev_ycbcr_to_rgb(float yRaw, float2 cRaw, constant dev_Uniforms &u) {
    float y = (yRaw * u.srcRange.x - u.srcRange.y) / u.srcRange.z;
    float2 c = (cRaw * u.srcRange.x - 128.0f) / u.srcRange.w;
    float kr = u.matrixAndDstY.x;
    float kb = u.matrixAndDstY.y;
    float kg = 1.0f - kr - kb;
    float r = y + 2.0f * (1.0f - kr) * c.y;
    float b = y + 2.0f * (1.0f - kb) * c.x;
    float g = (y - kr * r - kb * b) / kg;
    return float3(r, g, b);
}

static inline float3 dev_sample_ycbcr(
    texture2d<float, access::sample> srcY,
    texture2d<float, access::sample> srcC,
    float2 q,
    float2 lumaSize,
    constant dev_Uniforms &u
) {
    bool linearLuma = (u.layout.w & dev_flag_linear_sample) != 0u;
    float yRaw = linearLuma
        ? srcY.sample(dev_linear_sampler, q).r
        : srcY.sample(dev_nearest_sampler, q).r;
    float2 cq = dev_chroma_uv(q, lumaSize, u.layout.x, u.layout.y);
    float2 cRaw = srcC.sample(dev_linear_sampler, cq).rg;
    return dev_ycbcr_to_rgb(yRaw, cRaw, u);
}

static inline float3 dev_sample_rgb(
    texture2d<float, access::sample> srcRGB,
    float2 q,
    constant dev_Uniforms &u
) {
    bool linearSample = (u.layout.w & dev_flag_linear_sample) != 0u;
    return linearSample
        ? srcRGB.sample(dev_linear_sampler, q).rgb
        : srcRGB.sample(dev_nearest_sampler, q).rgb;
}

/// Jimenez Interleaved Gradient Noise in (-0.5, +0.5) LSB; scaled by 0.999 so
/// exact integer code values (e.g. 0, 128, 255) never flip by a 1-ULP boundary tie.
static inline float dev_ign(float2 p) {
    return (fract(52.9829189f * fract(dot(p, float2(0.06711056f, 0.00583715f)))) - 0.5f) * 0.999f;
}

static inline float dev_encode_luma(float y, float grain, constant dev_Uniforms &u) {
    float yOff = u.matrixAndDstY.z;
    float yRng = u.matrixAndDstY.w;
    float v = yOff + yRng * saturate(y);
    if ((u.layout.w & dev_flag_dst_10bit) != 0u) {
        float code10 = clamp(rint(v * 4.0f), 0.0f, 1023.0f);
        return (code10 * 64.0f) / 65535.0f;
    }
    if ((u.layout.w & dev_flag_dither_8bit) != 0u) {
        v += grain;
    }
    return clamp(v, yOff, min(yOff + yRng, 255.0f)) / 255.0f;
}

static inline float2 dev_encode_chroma(float2 cbcr, float grain, constant dev_Uniforms &u) {
    float cRng = u.dstAndLut.x;
    float2 v = 128.0f + cRng * clamp(cbcr, -0.5f, 0.5f);
    if ((u.layout.w & dev_flag_dst_10bit) != 0u) {
        float2 code10 = clamp(rint(v * 4.0f), 0.0f, 1023.0f);
        return (code10 * 64.0f) / 65535.0f;
    }
    if ((u.layout.w & dev_flag_dither_8bit) != 0u) {
        v += grain;
    }
    float cMin = max(0.0f, 128.0f - cRng * 0.5f);
    float cMax = min(255.0f, 128.0f + cRng * 0.5f);
    return clamp(v, cMin, cMax) / 255.0f;
}

static inline float4 dev_encode_rgb(float3 rgb, uint2 at, constant dev_Uniforms &u) {
    if ((u.layout.w & dev_flag_dst_float) != 0u) {
        return float4(saturate(rgb), 1.0f);
    }
    if ((u.layout.w & dev_flag_dither_8bit) != 0u) {
        float grain = dev_ign(float2(at)) / 255.0f;
        return float4(saturate(rgb + grain), 1.0f);
    }
    return float4(saturate(rgb), 1.0f);
}

// MARK: - Compute Kernels

kernel void dev_develop_ycbcr_to_ycbcr(
    texture2d<float, access::sample> srcY  [[texture(0)]],
    texture2d<float, access::sample> srcC  [[texture(1)]],
    texture2d<float, access::write>  dstY  [[texture(2)]],
    texture2d<float, access::write>  dstC  [[texture(3)]],
    texture3d<float, access::sample> lut3D [[texture(4)]],
    texture2d<float, access::sample> lut1D [[texture(5)]],
    constant dev_Uniforms &u               [[buffer(0)]],
    uint2 at                               [[thread_position_in_grid]]
) {
    uint dstYW = dstY.get_width();
    uint dstYH = dstY.get_height();
    uint dstCW = dstC.get_width();
    uint dstCH = dstC.get_height();
    uint rows = (u.layout.z != 0u) ? 1u : 2u;
    uint gridW = max(dstCW, (dstYW + 1u) / 2u);
    uint gridH = max(dstCH, (dstYH + rows - 1u) / rows);
    if (at.x >= gridW || at.y >= gridH) { return; }

    float2 dstSize = float2(dstYW, dstYH);
    float2 srcLumaSize = float2(srcY.get_width(), srcY.get_height());
    float2 cbcrSum = float2(0.0f);
    float count = 0.0f;

    for (uint dy = 0u; dy < rows; ++dy) {
        for (uint dx = 0u; dx < 2u; ++dx) {
            uint2 p = uint2(at.x * 2u + dx, at.y * rows + dy);
            if (p.x >= dstYW || p.y >= dstYH) { continue; }
            float2 q = dev_raw_uv((float2(p) + 0.5f) / dstSize, u.mode.z);
            float3 enc = dev_sample_ycbcr(srcY, srcC, q, srcLumaSize, u);
            float3 v = dev_apply_look(enc, u, lut3D, lut1D);
            float y = dot(v, dev_luma_709);
            float yOut = dev_encode_luma(y, dev_ign(float2(p)), u);
            dstY.write(float4(yOut, 0.0f, 0.0f, 1.0f), p);
            cbcrSum += float2((v.b - y) / 1.8556f, (v.r - y) / 1.5748f);
            count += 1.0f;
        }
    }

    if (at.x < dstCW && at.y < dstCH && count > 0.0f) {
        float2 cOut = dev_encode_chroma(cbcrSum / count, dev_ign(float2(at) + float2(17.0f, 31.0f)), u);
        dstC.write(float4(cOut, 0.0f, 1.0f), at);
    }
}

kernel void dev_develop_ycbcr_to_bgra(
    texture2d<float, access::sample> srcY   [[texture(0)]],
    texture2d<float, access::sample> srcC   [[texture(1)]],
    texture2d<float, access::write>  dstRGB [[texture(2)]],
    texture3d<float, access::sample> lut3D  [[texture(3)]],
    texture2d<float, access::sample> lut1D  [[texture(4)]],
    constant dev_Uniforms &u                [[buffer(0)]],
    uint2 at                                [[thread_position_in_grid]]
) {
    uint width = dstRGB.get_width();
    uint height = dstRGB.get_height();
    if (at.x >= width || at.y >= height) { return; }

    float2 dstSize = float2(width, height);
    float2 srcLumaSize = float2(srcY.get_width(), srcY.get_height());
    float2 q = dev_raw_uv((float2(at) + 0.5f) / dstSize, u.mode.z);
    float3 enc = dev_sample_ycbcr(srcY, srcC, q, srcLumaSize, u);
    float3 v = dev_apply_look(enc, u, lut3D, lut1D);
    dstRGB.write(dev_encode_rgb(v, at, u), at);
}

kernel void dev_develop_rgb_to_ycbcr(
    texture2d<float, access::sample> srcRGB [[texture(0)]],
    texture2d<float, access::write>  dstY   [[texture(1)]],
    texture2d<float, access::write>  dstC   [[texture(2)]],
    texture3d<float, access::sample> lut3D  [[texture(3)]],
    texture2d<float, access::sample> lut1D  [[texture(4)]],
    constant dev_Uniforms &u                [[buffer(0)]],
    uint2 at                                [[thread_position_in_grid]]
) {
    uint dstYW = dstY.get_width();
    uint dstYH = dstY.get_height();
    uint dstCW = dstC.get_width();
    uint dstCH = dstC.get_height();
    uint rows = (u.layout.z != 0u) ? 1u : 2u;
    uint gridW = max(dstCW, (dstYW + 1u) / 2u);
    uint gridH = max(dstCH, (dstYH + rows - 1u) / rows);
    if (at.x >= gridW || at.y >= gridH) { return; }

    float2 dstSize = float2(dstYW, dstYH);
    float2 cbcrSum = float2(0.0f);
    float count = 0.0f;

    for (uint dy = 0u; dy < rows; ++dy) {
        for (uint dx = 0u; dx < 2u; ++dx) {
            uint2 p = uint2(at.x * 2u + dx, at.y * rows + dy);
            if (p.x >= dstYW || p.y >= dstYH) { continue; }
            float2 q = dev_raw_uv((float2(p) + 0.5f) / dstSize, u.mode.z);
            float3 enc = dev_sample_rgb(srcRGB, q, u);
            float3 v = dev_apply_look(enc, u, lut3D, lut1D);
            float y = dot(v, dev_luma_709);
            float yOut = dev_encode_luma(y, dev_ign(float2(p)), u);
            dstY.write(float4(yOut, 0.0f, 0.0f, 1.0f), p);
            cbcrSum += float2((v.b - y) / 1.8556f, (v.r - y) / 1.5748f);
            count += 1.0f;
        }
    }

    if (at.x < dstCW && at.y < dstCH && count > 0.0f) {
        float2 cOut = dev_encode_chroma(cbcrSum / count, dev_ign(float2(at) + float2(17.0f, 31.0f)), u);
        dstC.write(float4(cOut, 0.0f, 1.0f), at);
    }
}

kernel void dev_develop_rgb_to_bgra(
    texture2d<float, access::sample> srcRGB [[texture(0)]],
    texture2d<float, access::write>  dstRGB [[texture(1)]],
    texture3d<float, access::sample> lut3D  [[texture(2)]],
    texture2d<float, access::sample> lut1D  [[texture(3)]],
    constant dev_Uniforms &u                [[buffer(0)]],
    uint2 at                                [[thread_position_in_grid]]
) {
    uint width = dstRGB.get_width();
    uint height = dstRGB.get_height();
    if (at.x >= width || at.y >= height) { return; }

    float2 dstSize = float2(width, height);
    float2 q = dev_raw_uv((float2(at) + 0.5f) / dstSize, u.mode.z);
    float3 enc = dev_sample_rgb(srcRGB, q, u);
    float3 v = dev_apply_look(enc, u, lut3D, lut1D);
    dstRGB.write(dev_encode_rgb(v, at, u), at);
}
