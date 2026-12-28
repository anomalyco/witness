#include <metal_stdlib>
using namespace metal;

struct space_Vertex {
    packed_float3 pos;
    packed_float3 normal;
    packed_float4 color;
    packed_float3 bary;
    float pad;
};

struct space_Uniforms {
    float4x4 viewProj;
    float4x4 model;
    float4 tint;
    float4 params;      // x: shadeMode, y: cutY, z: fadeStart, w: fadeEnd
    float4 centerAndBg; // xyz: scene center, w: useVertexColor / extra
    float4 bgColor;     // #101214 (0.0627, 0.0706, 0.0784, 1.0)
};

static_assert(sizeof(space_Vertex) == 56, "space_Vertex must be 56 bytes (14 floats).");
static_assert(alignof(space_Vertex) == 4, "space_Vertex must be 4-byte aligned.");
static_assert(sizeof(space_Uniforms) == 192, "space_Uniforms must be 192 bytes.");

enum space_ShadeMode : int {
    space_ShadeUnlit       = 0,
    space_ShadeClay        = 1,
    space_ShadeVertexColor = 2,
    space_ShadeClasses     = 3,
    space_ShadeWire        = 4,
    space_ShadeTube        = 5
};

struct space_VertOut {
    float4 position [[position]];
    float3 worldPos;
    float3 worldNormal;
    float4 color;
    float3 bary;
};

struct space_FilmOut {
    float4 position [[position]];
    float2 uv;
};

static constant float3 space_keyDirRaw         = float3(0.68f, 0.32f, 0.66f);
static constant float3 space_fillDirRaw        = float3(-0.78f, 0.18f, 0.52f);
static constant float3 space_keyTint           = float3(1.045f, 1.008f, 0.945f);
static constant float3 space_fillTint          = float3(0.920f, 0.972f, 1.060f);
static constant float3 space_skyTint           = float3(1.008f, 1.004f, 0.994f);
static constant float3 space_skyAmbientTint    = float3(1.010f, 1.005f, 0.995f);
static constant float3 space_groundAmbientTint = float3(0.960f, 0.980f, 1.020f);
static constant float3 space_undersideDrop     = float3(0.065f, 0.060f, 0.050f);
static constant float3 space_wireBase          = float3(27.0f / 255.0f, 30.0f / 255.0f, 34.0f / 255.0f);   // #1B1E22
static constant float3 space_inkColor          = float3(242.0f / 255.0f, 242.0f / 255.0f, 239.0f / 255.0f); // #F2F2EF
static constant float  space_wireAlpha         = 0.55f;
static constant float  space_cutRimWidth       = 0.028f;
static constant float  space_disableLimit      = 5.0e5f;
static constant float  space_filmAlpha         = 0.96f;

static inline float3 space_safeNormalize(float3 v, float3 fallback) {
    const float lenSq = dot(v, v);
    if (!(lenSq > 1.0e-12f) || lenSq > 1.0e30f) {
        return fallback;
    }
    return v * rsqrt(lenSq);
}

static inline float space_radialVisibility(float2 worldXZ, float2 centerXZ, float fadeStart, float fadeEnd) {
    if (!(fadeStart < space_disableLimit) || !(fadeEnd > fadeStart + 1.0e-5f)) {
        return 1.0f;
    }
    const float2 delta = worldXZ - centerXZ;
    const float distSq = dot(delta, delta);
    if (!(distSq >= 0.0f)) {
        return 1.0f;
    }
    return 1.0f - smoothstep(fadeStart, fadeEnd, sqrt(distSq));
}

static inline float space_wireframeMask(float3 bary, float3 baryFw) {
    const float barySum = bary.x + bary.y + bary.z;
    if (!(barySum > 0.5f)) {
        return 0.0f;
    }
    const float3 safeBary = fmax(bary, float3(0.0f));
    const float3 safeFw = fmax(baryFw, float3(1.0e-5f));
    const float3 edgePx = safeBary / safeFw;
    const float minEdgePx = min(edgePx.x, min(edgePx.y, edgePx.z));
    const float line = 1.0f - smoothstep(0.20f, 1.25f, minEdgePx);
    // Ease line weight on sub-pixel triangles so dense distant geometry stays delicate instead of blooming solid.
    const float maxFw = max(safeFw.x, max(safeFw.y, safeFw.z));
    const float densityFade = mix(1.0f, 0.35f, smoothstep(0.35f, 1.25f, maxFw));
    return line * densityFade;
}

static inline float3 space_clayLighting(float3 n, float3 keyDir, float3 fillDir, float relY) {
    const float hemiUp = saturate(n.y);
    const float hemiDown = saturate(-n.y);
    const float hemiMix = 0.5f + 0.5f * clamp(n.y, -1.0f, 1.0f);
    const float ndlKey = saturate(dot(n, keyDir));
    const float ndlFill = saturate(dot(n, fillDir));

    const float3 ambient = 0.40f * mix(space_groundAmbientTint, space_skyAmbientTint, hemiMix)
                         - space_undersideDrop * hemiDown;
    const float3 sky = 0.34f * hemiUp * space_skyTint;
    const float3 key = 0.24f * ndlKey * space_keyTint;
    const float3 fill = 0.12f * ndlFill * space_fillTint;

    // Subtle vertical grounding separates floors, tabletops, and wall bases like a museum model.
    const float heightGround = mix(0.95f, 1.02f, smoothstep(-0.90f, 0.90f, relY));
    return (ambient + sky + key + fill) * heightGround;
}

static inline float3 space_applySectionCutRim(
    float3 shaded,
    float worldY,
    float cutY,
    float cutFw,
    float normalY,
    int mode
) {
    if (!(cutY < space_disableLimit)) {
        return shaded;
    }
    const float distBelowCut = cutY - worldY;
    if (!(distBelowCut < space_cutRimWidth)) {
        return shaded;
    }
    const float safeDist = fmax(distBelowCut, 0.0f);
    const float safeCutFw = (cutFw >= 0.0f) ? min(cutFw, 1.0f) : 0.0f;
    const float rimAA = clamp(safeCutFw * 1.15f, 0.0015f, 0.010f);
    const float rimBand = 1.0f - smoothstep(space_cutRimWidth - rimAA, space_cutRimWidth, safeDist);
    const float rimLip = 1.0f - smoothstep(0.0f, fmax(0.007f, rimAA), safeDist);
    const float slopeWeight = 1.0f - 0.65f * smoothstep(0.84f, 0.98f, fabs(normalY));
    const float baseStrength = (mode == space_ShadeClay) ? 0.50f
                             : (mode == space_ShadeWire) ? 0.52f
                             : 0.44f;
    const float rimAmount = saturate((baseStrength * rimBand + 0.22f * rimLip) * slopeWeight);
    return mix(shaded, space_inkColor, rimAmount);
}

vertex space_VertOut space_vertex(
    const device space_Vertex *verts [[buffer(0)]],
    constant space_Uniforms &u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    const space_Vertex v = verts[vid];
    const float4 worldPos4 = u.model * float4(float3(v.pos), 1.0f);
    const float3 rawWorldNormal = (u.model * float4(float3(v.normal), 0.0f)).xyz;

    space_VertOut out;
    out.position = u.viewProj * worldPos4;
    out.worldPos = worldPos4.xyz;
    out.worldNormal = space_safeNormalize(rawWorldNormal, float3(0.0f, 1.0f, 0.0f));
    out.color = float4(v.color);
    out.bary = float3(v.bary);
    return out;
}

fragment float4 space_fragment(
    space_VertOut in [[stage_in]],
    constant space_Uniforms &u [[buffer(1)]],
    bool isFront [[front_facing]]
) {
    // Evaluate screen-space derivatives in uniform control flow prior to any discard.
    const float3 baryFw = fwidth(in.bary);
    const float cutFw = fwidth(in.worldPos.y);

    const float cutY = u.params.y;
    if (in.worldPos.y > cutY) {
        discard_fragment();
    }

    const float seen = space_radialVisibility(in.worldPos.xz, u.centerAndBg.xz, u.params.z, u.params.w);
    if (seen <= 0.0005f) {
        discard_fragment();
    }

    const float rawMode = (u.params.x >= 0.0f) ? min(u.params.x, 5.0f) : 0.0f;
    const int mode = int(rawMode + 0.5f);
    const float useVC = (u.centerAndBg.w > 0.0f) ? min(u.centerAndBg.w, 1.0f) : 0.0f;

    const float3 rawN = space_safeNormalize(in.worldNormal, float3(0.0f, 1.0f, 0.0f));
    const float3 meshN = isFront ? rawN : -rawN;
    const float3 keyDir = normalize(space_keyDirRaw);
    const float3 fillDir = normalize(space_fillDirRaw);
    const float relY = in.worldPos.y - u.centerAndBg.y;

    float3 shaded = u.tint.rgb;
    float baseAlpha = u.tint.a;
    bool isMesh = false;

    switch (mode) {
        case space_ShadeClay: {
            isMesh = true;
            const float3 albedo = mix(u.tint.rgb, u.tint.rgb * in.color.rgb, useVC);
            const float vcAlpha = (in.color.a > 0.001f) ? in.color.a : 1.0f;
            shaded = albedo * space_clayLighting(meshN, keyDir, fillDir, relY);
            baseAlpha = mix(u.tint.a, u.tint.a * vcAlpha, useVC);
            break;
        }
        case space_ShadeVertexColor: {
            isMesh = true;
            const float hemiUp = saturate(meshN.y);
            const float hemiDown = saturate(-meshN.y);
            const float ndlKey = saturate(dot(meshN, keyDir));
            const float ndlFill = saturate(dot(meshN, fillDir));
            const float3 lit = float3(0.72f)
                             + 0.18f * hemiUp * space_skyTint
                             + 0.14f * ndlKey * space_keyTint
                             + 0.07f * ndlFill * space_fillTint
                             - float3(0.05f) * hemiDown;
            shaded = (in.color.rgb * u.tint.rgb) * lit;
            baseAlpha = u.tint.a * ((in.color.a > 0.001f) ? in.color.a : 1.0f);
            break;
        }
        case space_ShadeClasses: {
            isMesh = true;
            const float hemiUp = saturate(meshN.y);
            const float hemiDown = saturate(-meshN.y);
            const float ndlKey = saturate(dot(meshN, keyDir));
            const float ndlFill = saturate(dot(meshN, fillDir));
            const float heightGround = mix(0.96f, 1.02f, smoothstep(-0.90f, 0.90f, relY));
            const float3 lit = (float3(0.56f)
                              + 0.26f * hemiUp
                              + 0.20f * ndlKey * mix(float3(1.0f), space_keyTint, 0.45f)
                              + 0.10f * ndlFill * mix(float3(1.0f), space_fillTint, 0.45f)
                              - float3(0.06f) * hemiDown) * heightGround;
            shaded = (in.color.rgb * u.tint.rgb) * lit;
            baseAlpha = u.tint.a * ((in.color.a > 0.001f) ? in.color.a : 1.0f);
            break;
        }
        case space_ShadeWire: {
            isMesh = true;
            const float hemiUp = saturate(meshN.y);
            const float hemiDown = saturate(-meshN.y);
            const float ndlKey = saturate(dot(meshN, keyDir));
            const float ndlFill = saturate(dot(meshN, fillDir));
            const float matteLight = 0.80f + 0.30f * hemiUp + 0.20f * ndlKey + 0.08f * ndlFill - 0.10f * hemiDown;
            const float3 matteClay = space_wireBase * matteLight;
            const float wireMask = space_wireframeMask(in.bary, baryFw);
            shaded = mix(matteClay, space_inkColor, space_wireAlpha * wireMask);
            baseAlpha = u.tint.a;
            break;
        }
        case space_ShadeTube: {
            const float4 base = mix(u.tint, u.tint * in.color, useVC);
            const float tubeLight = 0.76f + 0.24f * saturate(rawN.y) + 0.08f * saturate(dot(rawN, keyDir));
            shaded = base.rgb * tubeLight;
            baseAlpha = base.a;
            break;
        }
        case space_ShadeUnlit:
        default: {
            const float4 base = mix(u.tint, u.tint * in.color, useVC);
            shaded = base.rgb;
            baseAlpha = base.a;
            break;
        }
    }

    if (isMesh) {
        if (seen < 0.9995f) {
            // Interleaved gradient noise dithered discard so fading outer mesh stops
            // writing depth and occluding interior geometry instead of hard-popping at fadeEnd.
            const float ign = fract(52.9829189f * fract(dot(floor(in.position.xy), float2(0.06711056f, 0.00583715f))));
            if (seen <= ign) {
                discard_fragment();
            }
        }
        shaded = space_applySectionCutRim(shaded, in.worldPos.y, cutY, cutFw, meshN.y, mode);
        return float4(saturate(shaded), saturate(baseAlpha));
    }

    return float4(saturate(shaded), saturate(baseAlpha * seen));
}

vertex space_FilmOut space_film_vertex(
    constant float4 *verts [[buffer(0)]],
    constant space_Uniforms &u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    const uint idx = min(vid, 3u);
    const float4 worldPos4 = u.model * float4(verts[idx].xyz, 1.0f);

    space_FilmOut out;
    out.position = u.viewProj * worldPos4;
    out.uv = verts[idx + 4u].xy;
    return out;
}

fragment float4 space_film_fragment(
    space_FilmOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]]
) {
    constexpr sampler space_filmSampler(
        coord::normalized,
        address::clamp_to_edge,
        filter::linear,
        mip_filter::none
    );
    const float3 rgb = tex.sample(space_filmSampler, in.uv).rgb;
    return float4(saturate(rgb), space_filmAlpha);
}
