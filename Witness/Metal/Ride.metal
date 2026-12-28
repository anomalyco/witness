#include <metal_stdlib>
using namespace metal;

enum ride_Preset : int {
    ride_PresetElevator = 0,
    ride_PresetTV       = 1,
    ride_PresetSiren    = 2,
    ride_PresetFire     = 3,
    ride_PresetWarm     = 4,
    ride_PresetCool     = 5
};

struct ride_Uniforms {
    float4 a;
    float4 b;
};

struct ride_VertOut {
    float4 position [[position]];
    float2 uv;
};

struct ride_TvScene {
    float3 color;
    float2 tilt;
};

static constant float ride_kPi          = 3.14159265358979323846f;
static constant float ride_kHalfMax     = 65504.0f;
static constant float ride_kTvCutPeriod = 2.65f;
static constant float ride_kTvCutJitter = 0.425f;

static constant float3 ride_kElevatorColor = float3(1.0f, 0.93f, 0.83f);
static constant float3 ride_kWarmColor     = float3(1.0f, 0.62f, 0.31f);
static constant float3 ride_kCoolColor     = float3(0.95f, 0.98f, 1.0f);

static constant float3 ride_kSirenRed     = float3(1.0f, 0.038f, 0.016f);
static constant float3 ride_kSirenBlue    = float3(0.028f, 0.17f, 1.0f);
static constant float3 ride_kSirenAmbient = float3(0.006f, 0.007f, 0.011f);

static constant float3 ride_kFireEmber = float3(0.92f, 0.19f, 0.016f);
static constant float3 ride_kFireAmber = float3(1.0f, 0.35f, 0.040f);
static constant float3 ride_kFireGold  = float3(1.0f, 0.46f, 0.078f);

static constant float3 ride_kTvNeutral = float3(0.66f, 0.80f, 0.98f);
static constant float3 ride_kTvPalette[6] = {
    float3(0.46f, 0.68f, 1.00f),
    float3(0.28f, 0.52f, 0.98f),
    float3(0.36f, 0.78f, 0.96f),
    float3(0.68f, 0.82f, 1.00f),
    float3(0.84f, 0.91f, 1.00f),
    float3(0.76f, 0.80f, 0.88f)
};

static inline float ride_hash11(uint n) {
    uint x = n * 747796405u + 2891336453u;
    uint word = ((x >> ((x >> 28u) + 4u)) ^ x) * 277803737u;
    word = (word >> 22u) ^ word;
    return float(word >> 8u) * (1.0f / 16777216.0f);
}

static inline float ride_noise1(float x, uint seed) {
    float i = floor(x);
    float f = x - i;
    float s = f * f * (3.0f - 2.0f * f);
    uint idx = uint(int(i)) + seed * 1013904223u;
    return mix(ride_hash11(idx), ride_hash11(idx + 1u), s);
}

static inline float3 ride_evalElevator(float2 uv, float floorPhase, float doors) {
    float phase = (floorPhase >= 0.0f && floorPhase <= 1.0f) ? floorPhase : fract(floorPhase);
    float d = saturate(doors);
    float c = mix(-0.85f, 1.85f, phase / 0.42f);
    float y = (uv.y - c) / 0.24f;
    float band = phase < 0.42f ? exp(-y * y) : 0.0f;
    float edge = abs(uv.x - 0.5f) - (d * 0.58f - 0.02f);
    float door = d > 0.0f ? 1.0f - smoothstep(-0.02f, 0.02f, edge) : 0.0f;
    return ride_kElevatorColor * max(0.012f + band, door);
}

static inline float ride_tvCutTime(int k) {
    uint uk = uint(k) * 2654435761u + 17u;
    float jitter = (ride_hash11(uk) * 2.0f - 1.0f) * ride_kTvCutJitter;
    return float(k) * ride_kTvCutPeriod + jitter;
}

static inline ride_TvScene ride_tvScene(int k, float reduceMotion) {
    uint base = uint(k) * 3266489917u + 101u;
    float hPalA = ride_hash11(base);
    float hPalB = ride_hash11(base + 1u);
    float hMix  = ride_hash11(base + 2u);
    float hLum  = ride_hash11(base + 3u);
    float hTx   = ride_hash11(base + 4u);
    float hTy   = ride_hash11(base + 5u);

    uint idxA = min(uint(hPalA * 6.0f), 5u);
    uint idxB = min(uint(hPalB * 6.0f), 5u);
    float3 tint = mix(ride_kTvPalette[idxA], ride_kTvPalette[idxB], hMix * 0.45f);
    tint = mix(tint, ride_kTvNeutral, reduceMotion * 0.45f);

    float parity = (uint(k) & 1u) == 0u ? -0.09f : 0.09f;
    float lum = mix(0.22f, 0.84f, saturate(hLum + parity));
    lum = mix(lum, 0.54f, reduceMotion * 0.62f);

    float tiltAmp = mix(0.10f, 0.03f, reduceMotion);
    float2 tilt = float2(hTx * 2.0f - 1.0f, hTy * 2.0f - 1.0f) * tiltAmp;

    ride_TvScene scene;
    scene.color = tint * lum;
    scene.tilt = tilt;
    return scene;
}

static inline float3 ride_evalTV(float2 uv, float elapsed, float reduceMotion) {
    float ts = elapsed * mix(1.0f, 0.55f, reduceMotion);

    int k = int(floor(ts / ride_kTvCutPeriod));
    float cutStart = ride_tvCutTime(k);
    if (ts < cutStart) {
        k -= 1;
        cutStart = ride_tvCutTime(k);
    } else {
        float cutNext = ride_tvCutTime(k + 1);
        if (ts >= cutNext) {
            k += 1;
            cutStart = cutNext;
        }
    }

    float sinceCut = max(ts - cutStart, 0.0f);
    float hFade = ride_hash11(uint(k) * 2246822519u + 91u);
    float fadeNormal = mix(0.11f, 0.34f, hFade * hFade);
    float fadeDur = mix(fadeNormal, 1.15f, reduceMotion);
    float cutBlend = smoothstep(0.0f, fadeDur, sinceCut);

    ride_TvScene prevScene = ride_tvScene(k - 1, reduceMotion);
    ride_TvScene currScene = ride_tvScene(k, reduceMotion);
    float3 baseColor = mix(prevScene.color, currScene.color, cutBlend);
    float2 tilt = mix(prevScene.tilt, currScene.tilt, cutBlend);

    float drift   = (ride_noise1(ts * 0.85f, 11u) - 0.5f) * mix(0.16f, 0.07f, reduceMotion);
    float motion  = (ride_noise1(ts * 2.35f, 23u) - 0.5f) * mix(0.08f, 0.02f, reduceMotion);
    float shimmer = (ride_noise1(ts * 5.60f, 37u) - 0.5f) * mix(0.03f, 0.0f, reduceMotion);
    float flicker = 1.0f + drift + motion + shimmer;

    float coolDrift = (ride_noise1(ts * 0.52f, 53u) - 0.5f) * mix(0.10f, 0.03f, reduceMotion);
    float cyanDrift = (ride_noise1(ts * 0.91f, 71u) - 0.5f) * mix(0.06f, 0.02f, reduceMotion);
    float3 tintMod = float3(1.0f - coolDrift, 1.0f + cyanDrift, 1.0f + coolDrift * 0.65f);

    float2 centered = uv - 0.5f;
    float pictureBalance = 1.0f + dot(centered, tilt);
    float vy = abs(centered.y) * 2.0f;
    float vignette = 1.0f - 0.16f * smoothstep(0.28f, 1.0f, vy);

    float3 col = baseColor * tintMod * (flicker * pictureBalance * vignette);
    float peak = max(col.r, max(col.g, col.b));
    if (peak > 1.0f) {
        col /= peak;
    }
    return max(col, float3(0.0f));
}

static inline float ride_sirenPulse(float2 uv, float phase, float dir, float aspect, float reduceMotion) {
    float span = mix(0.48f, 0.56f, reduceMotion);
    if (phase >= span) {
        return 0.0f;
    }

    float s = phase / span;
    float env = max(sin(ride_kPi * s), 0.0f);
    env = mix(env * sqrt(env), env * env, reduceMotion);

    float startX = mix(-0.22f, 0.18f, reduceMotion);
    float endX = 1.0f - startX;
    float travel = dir > 0.0f ? s : (1.0f - s);
    float center = mix(startX, endX, travel);

    float baseWidth = mix(0.46f, 0.34f, smoothstep(0.5f, 2.0f, aspect));
    float width = mix(baseWidth, 0.92f, reduceMotion);
    float x = uv.x + (uv.y - 0.5f) * mix(0.06f, 0.0f, reduceMotion);
    float dx = (x - center) / width;
    float beam = exp(-dx * dx);

    float fill = mix(0.22f, 0.58f, reduceMotion);
    float spatial = mix(fill, 1.0f, beam);
    float vy = (uv.y - 0.5f) * 2.0f;
    float vFalloff = 1.0f - 0.08f * vy * vy;
    return env * spatial * vFalloff;
}

static inline float3 ride_evalSiren(float2 uv, float elapsed, float aspect, float reduceMotion) {
    float rate = mix(0.50f, 0.21f, reduceMotion);
    float cycle = fract(elapsed * rate + 0.16f);

    float red = ride_sirenPulse(uv, cycle, 1.0f, aspect, reduceMotion);
    float blue = ride_sirenPulse(uv, fract(cycle + 0.5f), -1.0f, aspect, reduceMotion);

    float peak = mix(0.98f, 0.62f, reduceMotion);
    float3 ambient = ride_kSirenAmbient * mix(1.0f, 3.0f, reduceMotion);
    return (ride_kSirenRed * red + ride_kSirenBlue * blue) * peak + ambient;
}

static inline float3 ride_evalFire(float2 uv, float elapsed, float aspect, float reduceMotion) {
    float tf = elapsed * mix(1.0f, 0.45f, reduceMotion);
    float depth = mix(1.0f, 0.35f, reduceMotion);

    float f1 = sin(tf * 1.37f + 0.40f);
    float f2 = sin(tf * 2.93f + 1.90f + 0.35f * f1);
    float f3 = sin(tf * 5.17f + 3.10f);
    float f4 = sin(tf * 8.63f + 0.80f + 0.25f * f2);
    float f5 = sin(tf * 13.81f + 4.70f);
    float globalFlicker = 0.34f * f1 + 0.28f * f2 + 0.20f * f3 + 0.12f * f4 + 0.06f * f5;

    float swayX = (uv.x - 0.5f) * mix(0.85f, 1.35f, smoothstep(0.5f, 2.0f, aspect));
    float plume1 = sin(uv.y * 2.60f - tf * 3.40f + swayX * 1.40f + 0.50f * f1);
    float plume2 = sin(uv.y * 4.50f - tf * 6.10f - swayX * 2.10f + 1.70f);
    float rising = (0.65f * plume1 + 0.35f * plume2) * mix(0.60f, 1.0f, uv.y);

    float energy = saturate(0.68f + (0.26f * globalFlicker + 0.08f * rising) * depth);

    float bottom = 1.0f - uv.y;
    float vGrad = mix(0.62f, 1.0f, smoothstep(0.0f, 1.0f, bottom + 0.07f * rising * depth));
    float hGlow = 1.0f - 0.12f * saturate(swayX * swayX * 1.6f);

    float3 col = mix(ride_kFireEmber, ride_kFireAmber, smoothstep(0.28f, 0.68f, energy));
    col = mix(col, ride_kFireGold, smoothstep(0.66f, 1.0f, energy));
    col *= mix(float3(0.94f, 0.96f, 1.22f), float3(1.0f, 0.94f, 0.72f), bottom);

    float lum = mix(0.32f, 1.0f, energy) * vGrad * hGlow;
    return col * lum;
}

vertex ride_VertOut ride_vertex(uint vid [[vertex_id]]) {
    float2 q = float2(float(vid & 1u), float((vid >> 1u) & 1u));
    ride_VertOut out;
    out.position = float4(q * 2.0f - 1.0f, 0.0f, 1.0f);
    out.uv = q;
    return out;
}

fragment half4 ride_fragment(ride_VertOut in [[stage_in]], constant ride_Uniforms &u [[buffer(0)]]) {
    float floorPhase = u.a.x;
    float doors = u.a.y;
    float level = saturate(u.a.z);
    float headroom = max(u.a.w, 1.0f);

    float elapsed = clamp(u.b.x, 0.0f, 864000.0f);
    int preset = int(round(clamp(u.b.y, -1.0f, 16.0f)));
    float reduceMotion = saturate(u.b.z);
    float aspect = u.b.w > 0.01f ? clamp(u.b.w, 0.2f, 5.0f) : 0.46f;

    float3 radiance;
    switch (preset) {
        case ride_PresetTV:
            radiance = ride_evalTV(in.uv, elapsed, reduceMotion);
            break;
        case ride_PresetSiren:
            radiance = ride_evalSiren(in.uv, elapsed, aspect, reduceMotion);
            break;
        case ride_PresetFire:
            radiance = ride_evalFire(in.uv, elapsed, aspect, reduceMotion);
            break;
        case ride_PresetWarm:
            radiance = ride_kWarmColor;
            break;
        case ride_PresetCool:
            radiance = ride_kCoolColor;
            break;
        case ride_PresetElevator:
        default:
            radiance = ride_evalElevator(in.uv, floorPhase, doors);
            break;
    }

    float ceiling = min(headroom * 1.05f, ride_kHalfMax);
    float3 col = clamp(radiance * (level * headroom), float3(0.0f), float3(ceiling));
    return half4(half3(col), 1.0h);
}
