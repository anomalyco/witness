#include <metal_stdlib>
using namespace metal;

// Witness v2 — Onboarding 3D CAD / cinema-instrument shaders.
// All symbols use the onb_ prefix. Outputs straight (non-premultiplied) alpha
// for sourceAlpha / oneMinusSourceAlpha blending over a #000000 canvas.

constant float3 onb_ink = float3(0.949f, 0.949f, 0.937f);
constant float3 onb_keyDir = float3(0.4197f, 0.7995f, 0.4297f);
constant float3 onb_fillDir = float3(-0.6795f, 0.3597f, -0.6395f);
constant float onb_twoPi = 6.2831853f;

constant float2 onb_gridCorners[6] = {
    float2(-1.0f, -1.0f),
    float2(-1.0f,  1.0f),
    float2( 1.0f,  1.0f),
    float2(-1.0f, -1.0f),
    float2( 1.0f,  1.0f),
    float2( 1.0f, -1.0f)
};

// MARK: - Shared Types

struct onb_Vertex {
    packed_float3 pos;
    packed_float3 normal;
    packed_float4 color;
};
static_assert(sizeof(onb_Vertex) == 40, "onb_Vertex must be 40 bytes");

struct onb_Uniforms {
    float4x4 viewProj;
    float4x4 model;
    float4 params;
    float4 tint;
};
static_assert(sizeof(onb_Uniforms) == 160, "onb_Uniforms must be 160 bytes");

struct onb_VertOut {
    float4 position [[position]];
    float3 worldPos;
    float3 worldNormal;
    float4 color;
    float3 fadeAndMode [[flat]];
};

struct onb_Point {
    packed_float3 pos;
    float phase;
    float baseAlpha;
    float sizePt;
};
static_assert(sizeof(onb_Point) == 24, "onb_Point must be 24 bytes");

struct onb_PointUniforms {
    float4x4 viewProj;
    float4 sweep;
    float4 scaleAndFade;
};
static_assert(sizeof(onb_PointUniforms) == 96, "onb_PointUniforms must be 96 bytes");

struct onb_PointOut {
    float4 position [[position]];
    float pointSize [[point_size]];
    float alpha;
};

struct onb_GridOut {
    float4 position [[position]];
    float2 localXZ;
    float2 worldXZ;
    float4 gridParams [[flat]];
    float4 tint [[flat]];
};

// MARK: - Helpers

static inline float onb_finiteOr(float x, float fallback) {
    return ((as_type<uint>(x) & 0x7F800000u) != 0x7F800000u) ? x : fallback;
}

static inline float2 onb_finite2(float2 v, float2 fallback) {
    return float2(
        onb_finiteOr(v.x, fallback.x),
        onb_finiteOr(v.y, fallback.y)
    );
}

static inline float3 onb_finite3(float3 v, float3 fallback) {
    return float3(
        onb_finiteOr(v.x, fallback.x),
        onb_finiteOr(v.y, fallback.y),
        onb_finiteOr(v.z, fallback.z)
    );
}

static inline float4 onb_finite4(float4 v, float4 fallback) {
    return float4(
        onb_finiteOr(v.x, fallback.x),
        onb_finiteOr(v.y, fallback.y),
        onb_finiteOr(v.z, fallback.z),
        onb_finiteOr(v.w, fallback.w)
    );
}

static inline float onb_safeLength2(float2 v) {
    float d = dot(v, v);
    return sqrt(max(onb_finiteOr(d, 1e12f), 0.0f));
}

static inline float onb_safeLength3(float3 v) {
    float d = dot(v, v);
    return sqrt(max(onb_finiteOr(d, 1e12f), 0.0f));
}

static inline float onb_radialFade(float dist, float fadeStart, float fadeEnd) {
    float span = fadeEnd - fadeStart;
    if (span <= 1e-4f || fadeEnd <= 0.0f) {
        return 1.0f;
    }
    float t = saturate((dist - fadeStart) / span);
    return 1.0f - t * t * (3.0f - 2.0f * t);
}

static inline float3 onb_transformNormal(float4x4 model, float3 localNormal) {
    float3 c0 = onb_finite3(model[0].xyz, float3(1.0f, 0.0f, 0.0f));
    float3 c1 = onb_finite3(model[1].xyz, float3(0.0f, 1.0f, 0.0f));
    float3 c2 = onb_finite3(model[2].xyz, float3(0.0f, 0.0f, 1.0f));
    float3 r0 = cross(c1, c2);
    float3 r1 = cross(c2, c0);
    float3 r2 = cross(c0, c1);
    float det = dot(c0, r0);

    float3 raw = (fabs(det) > 1e-8f)
        ? ((r0 * localNormal.x + r1 * localNormal.y + r2 * localNormal.z) * (det < 0.0f ? -1.0f : 1.0f))
        : (c0 * localNormal.x + c1 * localNormal.y + c2 * localNormal.z);
    raw = onb_finite3(raw, float3(0.0f));

    float lenSq = dot(raw, raw);
    return (lenSq > 1e-10f && lenSq < 1e30f) ? (raw * rsqrt(lenSq)) : float3(0.0f);
}

static inline float onb_gridCoverage(float2 coord, float2 fw, float lineWidthPx) {
    float2 safeFw = max(fw, float2(1e-5f));
    float2 distToLine = fabs(fract(coord - float2(0.5f)) - float2(0.5f)) / safeFw;
    float2 line = float2(1.0f) - smoothstep(float2(lineWidthPx * 0.25f), float2(lineWidthPx), distToLine);
    float2 moireFade = float2(1.0f) - smoothstep(float2(0.32f), float2(0.72f), safeFw);
    float2 masked = line * moireFade;
    return max(masked.x, masked.y);
}

// MARK: - Pipeline 1: Solid / Line / Ribbon Geometry

vertex onb_VertOut onb_vertex(
    const device onb_Vertex *vertices [[buffer(0)]],
    constant onb_Uniforms &u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    onb_Vertex v = vertices[vid];

    float3 localPos = onb_finite3(float3(v.pos), float3(0.0f));
    float3 localNormal = onb_finite3(float3(v.normal), float3(0.0f));
    float4 vertColor = max(onb_finite4(float4(v.color), float4(1.0f)), float4(0.0f));
    float4 tint = max(onb_finite4(u.tint, float4(1.0f)), float4(0.0f));

    float4 worldPos4 = u.model * float4(localPos, 1.0f);
    float w = onb_finiteOr(worldPos4.w, 1.0f);
    float invW = (fabs(w) > 1e-5f) ? (1.0f / w) : 1.0f;
    float3 worldPos = onb_finite3(worldPos4.xyz * invW, float3(0.0f));
    float4 clipPos = onb_finite4(
        u.viewProj * float4(worldPos, 1.0f),
        float4(0.0f, 0.0f, -2.0f, 1.0f)
    );

    onb_VertOut out;
    out.position = clipPos;
    out.worldPos = worldPos;
    out.worldNormal = onb_transformNormal(u.model, localNormal);
    out.color = saturate(vertColor * tint);
    out.fadeAndMode = float3(
        onb_finiteOr(u.params.y, 0.0f),
        onb_finiteOr(u.params.z, 0.0f),
        onb_finiteOr(u.params.w, 0.0f)
    );
    return out;
}

fragment float4 onb_fragment(onb_VertOut in [[stage_in]]) {
    float4 base = saturate(onb_finite4(in.color, float4(0.0f)));
    float3 rgb = base.rgb;
    float alpha = base.a;

    float fadeStart = in.fadeAndMode.x;
    float fadeEnd = in.fadeAndMode.y;
    float litMode = in.fadeAndMode.z;

    if (litMode < 0.5f) {
        float radialDist = onb_safeLength2(in.worldPos.xz);
        alpha *= onb_radialFade(radialDist, fadeStart, fadeEnd);
    } else if (litMode < 1.5f) {
        float3 wn = onb_finite3(in.worldNormal, float3(0.0f));
        float nLenSq = dot(wn, wn);
        if (nLenSq > 1e-8f && nLenSq < 1e30f) {
            float3 n = wn * rsqrt(nLenSq);
            float hemi = 0.5f + 0.5f * n.y;
            float ndlKeyRaw = dot(n, onb_keyDir);
            float ndlKey = saturate((ndlKeyRaw + 0.35f) * (1.0f / 1.35f));
            float ndlFill = saturate(dot(n, onb_fillDir));
            float shade = 0.56f + 0.14f * hemi + 0.34f * ndlKey + 0.08f * ndlFill;

            float ridge = saturate(ndlKeyRaw);
            float r2 = ridge * ridge;
            float r4 = r2 * r2;
            float r8 = r4 * r4;
            float peak = max(rgb.r, max(rgb.g, rgb.b));
            rgb = rgb * shade + onb_ink * (0.045f * r8 * peak);
        }
        float radialDist = onb_safeLength2(in.worldPos.xz);
        alpha *= onb_radialFade(radialDist, fadeStart, fadeEnd);
    }

    rgb = saturate(rgb);
    alpha = saturate(alpha);
    if (alpha <= 0.0005f) {
        discard_fragment();
    }
    return float4(rgb, alpha);
}

// MARK: - Pipeline 2: Anti-Aliased Circular LiDAR Point Lattice

vertex onb_PointOut onb_point_vertex(
    const device onb_Point *points [[buffer(0)]],
    constant onb_PointUniforms &u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    onb_Point pt = points[vid];

    float3 worldPos = onb_finite3(float3(pt.pos), float3(0.0f));
    float phase = onb_finiteOr(pt.phase, 0.0f);
    float baseAlpha = saturate(onb_finiteOr(pt.baseAlpha, 0.0f));
    float sizePt = max(onb_finiteOr(pt.sizePt, 2.0f), 0.25f);

    float3 sweepOrigin = onb_finite3(u.sweep.xyz, float3(0.0f));
    float sweepRadius = onb_finiteOr(u.sweep.w, 0.0f);

    float displayScale = clamp(onb_finiteOr(u.scaleAndFade.x, 2.0f), 1.0f, 4.0f);
    float fadeStart = onb_finiteOr(u.scaleAndFade.y, 0.0f);
    float fadeEnd = onb_finiteOr(u.scaleAndFade.z, 0.0f);
    float staticMode = saturate(onb_finiteOr(u.scaleAndFade.w, 0.0f));

    float4 rawClip = u.viewProj * float4(worldPos, 1.0f);
    float rawW = onb_finiteOr(rawClip.w, -1.0f);
    bool inFront = rawW > 1e-4f;
    float4 clipPos = onb_finite4(rawClip, float4(0.0f, 0.0f, -2.0f, 1.0f));

    float radialDist = onb_safeLength2(worldPos.xz);
    float fade = onb_radialFade(radialDist, fadeStart, fadeEnd);

    float phaseWave = sin(fract(phase) * onb_twoPi);
    float grain = 1.0f + 0.08f * phaseWave;

    float wave = 0.0f;
    float motionMask = 1.0f - staticMode;
    if (motionMask > 0.001f && sweepRadius > 0.0f) {
        float stageScale = (fadeEnd > fadeStart + 1e-4f)
            ? clamp(fadeEnd * 0.10f, 0.22f, 0.85f)
            : 0.42f;
        float sweepDist = onb_safeLength3(worldPos - sweepOrigin);
        float delta = (sweepDist - sweepRadius) + phaseWave * (0.08f * stageScale);
        float bandWidth = (delta >= 0.0f) ? (0.80f * stageScale) : (1.60f * stageScale);
        float normDelta = clamp(delta / max(bandWidth, 1e-3f), -6.0f, 6.0f);
        float sweepActive = smoothstep(0.0f, 0.25f, sweepRadius);
        wave = exp(-(normDelta * normDelta)) * sweepActive * motionMask;
    }

    float viewDist = max(rawW, 0.25f);
    float distFactor = clamp(4.5f / (viewDist + 0.35f), 0.35f, 1.75f);
    float rawSizePx = sizePt * displayScale * distFactor * (1.0f + 0.12f * wave);

    float boost = min(baseAlpha * 1.45f, 0.38f);
    float alpha = inFront ? (saturate(baseAlpha * grain + wave * boost) * fade) : 0.0f;

    onb_PointOut out;
    out.position = clipPos;
    out.pointSize = inFront ? clamp(rawSizePx, 1.5f, 9.0f) : 1.5f;
    out.alpha = alpha;
    return out;
}

fragment float4 onb_point_fragment(onb_PointOut in [[stage_in]], float2 pc [[point_coord]]) {
    float dist = onb_safeLength2(pc - float2(0.5f));
    float disc = 1.0f - smoothstep(0.28f, 0.5f, dist);
    float alpha = saturate(onb_finiteOr(in.alpha, 0.0f)) * disc;
    if (alpha <= 0.001f) {
        discard_fragment();
    }
    return float4(onb_ink, alpha);
}

// MARK: - Pipeline 3: Procedural Anti-Aliased Metric CAD Floor Grid
// Draw 6 vertices (triangle) with onb_Uniforms at buffer(0):
// params = (minorStep, fadeStart, fadeEnd, majorEvery), tint = grid RGBA.

vertex onb_GridOut onb_grid_vertex(
    constant onb_Uniforms &u [[buffer(0)]],
    uint vid [[vertex_id]]
) {
    float rawStep = onb_finiteOr(u.params.x, 0.5f);
    float minorStep = (rawStep > 0.01f) ? clamp(rawStep, 0.05f, 100.0f) : 0.5f;

    float rawFadeStart = onb_finiteOr(u.params.y, 0.0f);
    float rawFadeEnd = onb_finiteOr(u.params.z, 0.0f);
    bool hasFade = (rawFadeEnd > rawFadeStart + 1e-4f) && (rawFadeEnd > 0.0f);
    float extent = hasFade ? clamp(rawFadeEnd * 1.15f, 2.0f, 500.0f) : 12.0f;
    float fadeStart = hasFade ? rawFadeStart : (extent * 0.45f);
    float fadeEnd = hasFade ? rawFadeEnd : (extent * 0.95f);

    float rawMajor = onb_finiteOr(u.params.w, 4.0f);
    float majorEvery = (rawMajor >= 1.5f) ? clamp(round(rawMajor), 2.0f, 16.0f) : 4.0f;

    float2 localXZ = onb_gridCorners[vid % 6u] * extent;
    float4 worldPos4 = u.model * float4(localXZ.x, 0.0f, localXZ.y, 1.0f);
    float w = onb_finiteOr(worldPos4.w, 1.0f);
    float invW = (fabs(w) > 1e-5f) ? (1.0f / w) : 1.0f;
    float3 worldPos = onb_finite3(worldPos4.xyz * invW, float3(0.0f));
    float4 clipPos = onb_finite4(
        u.viewProj * float4(worldPos, 1.0f),
        float4(0.0f, 0.0f, -2.0f, 1.0f)
    );

    onb_GridOut out;
    out.position = clipPos;
    out.localXZ = localXZ;
    out.worldXZ = worldPos.xz;
    out.gridParams = float4(minorStep, fadeStart, fadeEnd, majorEvery);
    out.tint = saturate(onb_finite4(u.tint, float4(0.180f, 0.192f, 0.212f, 1.0f)));
    return out;
}

fragment float4 onb_grid_fragment(onb_GridOut in [[stage_in]]) {
    float2 xzFw = max(onb_finite2(fwidth(in.localXZ), float2(10.0f)), float2(1e-5f));
    float2 localXZ = onb_finite2(in.localXZ, float2(0.0f));

    float minorStep = max(in.gridParams.x, 0.05f);
    float fadeStart = in.gridParams.y;
    float fadeEnd = in.gridParams.z;
    float majorStep = minorStep * max(in.gridParams.w, 2.0f);

    float2 minorFw = xzFw / minorStep;
    float2 majorFw = xzFw / majorStep;

    float minorCov = onb_gridCoverage(localXZ / minorStep, minorFw, 1.0f);
    float majorCov = onb_gridCoverage(localXZ / majorStep, majorFw, 1.15f);

    float2 axisDist = fabs(localXZ) / xzFw;
    float2 axisLine = (float2(1.0f) - smoothstep(float2(0.25f), float2(1.2f), axisDist))
        * (float2(1.0f) - smoothstep(float2(0.5f), float2(2.0f), majorFw));
    float axisCov = max(axisLine.x, axisLine.y);

    float weight = max(minorCov * 0.42f, max(majorCov * 0.82f, axisCov));
    float fade = onb_radialFade(onb_safeLength2(in.worldXZ), fadeStart, fadeEnd);
    float alpha = saturate(in.tint.a * weight * fade);
    if (alpha <= 0.0005f) {
        discard_fragment();
    }
    return float4(saturate(in.tint.rgb), alpha);
}
