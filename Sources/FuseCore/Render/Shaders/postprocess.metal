// FuseCore post-processing shaders: Deband, Anime4K (Fast / HQ), AMD CAS, and blit.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 pos [[position]];
    float2 uv;
};

struct PostUniforms {
    float strength;
    float passIndex;
    float lumaScale;
    float isLinear;   // 1.0 = linear light (.rgba16Float, .bgra8Unorm_srgb), 0.0 = gamma-encoded (.bgra8Unorm)
    float gamutMode;  // 0.0 = BT.709 / sRGB primaries, 1.0 = Display P3 primaries, 2.0 = BT.2020 primaries
    float _pad0;
    float _pad1;
    float _pad2;
};

struct ColorLUTUniforms {
    float3x3 toSRGB;
    float3x3 fromSRGB;
    float4 domainMinimum;
    float4 domainMaximum;
    float4 control;
};

static inline float3 cubeSRGBDecode(float3 value) {
    float3 v = abs(value);
    return sign(value) * select(v / 12.92, pow((v + 0.055) / 1.055, float3(2.4)), v > 0.04045);
}

static inline float3 cubeSRGBEncode(float3 value) {
    float3 v = abs(value);
    return sign(value) * select(v * 12.92, 1.055 * pow(v, float3(1.0 / 2.4)) - 0.055, v > 0.0031308);
}

// Display-referred SDR grading in sRGB code values, after color management and before overlays.
// Apply the LUT's delta within its input domain so identity leaves wide gamut excursions intact.
fragment float4 colorCubeFragment(
    VSOut in [[stage_in]],
    texture2d<float> source [[texture(0)]],
    texture3d<float> cube [[texture(1)]],
    sampler sourceSampler [[sampler(0)]],
    constant ColorLUTUniforms &u [[buffer(1)]]
) {
    constexpr sampler tableSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 pixel = source.sample(sourceSampler, in.uv);
    bool inLinear = u.control.z > 0.5;
    float3 linear = inLinear ? pixel.rgb : cubeSRGBDecode(pixel.rgb);
    float3 code = cubeSRGBEncode(u.toSRGB * linear);
    float3 minimum = u.domainMinimum.xyz, maximum = u.domainMaximum.xyz;
    float3 inDomain = clamp(code, minimum, maximum);
    float3 coordinates = (inDomain - minimum) / (maximum - minimum);
    coordinates = (coordinates * (u.control.x - 1.0) + 0.5) / u.control.x;
    float3 grade = cube.sample(tableSampler, coordinates).rgb;
    float3 graded = u.fromSRGB * cubeSRGBDecode(code + (grade - inDomain) * u.control.y);
    return float4(inLinear ? graded : cubeSRGBEncode(graded), pixel.a);
}

vertex VSOut postQuadVertex(uint vid [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    // rect = (x0, y0, x1, y1) in NDC
    float2 p[4] = {
        float2(rect.x, rect.y),
        float2(rect.z, rect.y),
        float2(rect.x, rect.w),
        float2(rect.z, rect.w)
    };
    float2 t[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    VSOut o;
    o.pos = float4(p[vid], 0.0, 1.0);
    o.uv = t[vid];
    return o;
}

static inline float luma709(float3 rgb) {
    return dot(rgb, float3(0.2126, 0.7152, 0.0722));
}

static inline float lumaP3(float3 rgb) {
    return dot(rgb, float3(0.228975, 0.691739, 0.079287));
}

static inline float luma2020(float3 rgb) {
    return dot(rgb, float3(0.2627, 0.6780, 0.0593));
}

static inline float computeLuma(float3 rgb, float gamutMode) {
    if (gamutMode > 1.5) return luma2020(rgb);
    if (gamutMode > 0.5) return lumaP3(rgb);
    return luma709(rgb);
}

static inline float3 toPerceptualRGB(float3 rgb, float lumaScale, float isLinear) {
    if (isLinear > 0.5) {
        float scale = max(lumaScale, 1.0);
        return pow(max(rgb / scale, float3(0.0)), float3(1.0 / 2.2));
    }
    return max(rgb, float3(0.0));
}

static inline float computePerceptualLuma(float3 rgb, constant PostUniforms &u) {
    float l = computeLuma(max(rgb, float3(0.0)), u.gamutMode);
    if (u.isLinear > 0.5) {
        float scale = max(u.lumaScale, 1.0);
        return pow(max(l / scale, 0.0), 1.0 / 2.2);
    }
    return l;
}

static inline float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// Multi-tap rotated sampling + triangular dithering to smooth low-gradient banding
// without blurring high-contrast edges.
fragment float4 debandFragment(
    VSOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler samp [[sampler(0)]],
    constant PostUniforms &u [[buffer(0)]]
) {
    float2 dims = float2(tex.get_width(), tex.get_height());
    float2 texel = 1.0 / max(dims, float2(1.0));
    float3 center = tex.sample(samp, in.uv).rgb;

    float s = clamp(u.strength, 0.0, 1.0);
    if (s <= 0.001) {
        return float4(center, 1.0);
    }

    float angle = hash12(in.uv * dims) * 6.2831853;
    float cs = cos(angle);
    float sn = sin(angle);
    float radius = mix(4.0, 14.0, s);

    float2 dirs[4] = {
        float2(cs, sn),
        float2(-sn, cs),
        float2(-cs, -sn),
        float2(sn, -cs)
    };

    float3 sum = float3(0.0);
    float maxDiff = 0.0;
    float3 centerPerceptual = toPerceptualRGB(center, u.lumaScale, u.isLinear);
    float threshold = mix(0.016, 0.06, s);

    for (int i = 0; i < 4; ++i) {
        float2 offset = dirs[i] * texel * radius;
        float3 sampleRGB = tex.sample(samp, clamp(in.uv + offset, float2(0.0), float2(1.0))).rgb;
        float3 samplePerceptual = toPerceptualRGB(sampleRGB, u.lumaScale, u.isLinear);
        float3 diff = abs(samplePerceptual - centerPerceptual);
        maxDiff = max(maxDiff, max(diff.r, max(diff.g, diff.b)));
        sum += sampleRGB;
    }

    float3 avg = sum * 0.25;
    float weight = 1.0 - smoothstep(threshold * 0.5, threshold, maxDiff);
    float3 result = mix(center, avg, weight * 0.75 * s);

    if (u.isLinear <= 0.5) {
        // Subtle triangular-PDF dither to break residual 8-bit quantization steps (encoded .bgra8Unorm only)
        float n1 = hash12(in.uv * dims + float2(17.0, 31.0));
        float n2 = hash12(in.uv * dims + float2(59.0, 83.0));
        float triNoise = (n1 - n2) * (s / 255.0);
        result = max(result + triNoise, float3(0.0));
    }

    return float4(result, 1.0);
}

// Anime4K-style fast pass: luminance gradient line thinning, edge restoration,
// and 3x3 neighborhood min/max anti-ringing clamp.
fragment float4 anime4kFastFragment(
    VSOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler samp [[sampler(0)]],
    constant PostUniforms &u [[buffer(0)]]
) {
    float2 dims = float2(tex.get_width(), tex.get_height());
    float2 px = 1.0 / max(dims, float2(1.0));

    float3 tl = tex.sample(samp, in.uv + float2(-px.x, -px.y)).rgb;
    float3 tc = tex.sample(samp, in.uv + float2(  0.0, -px.y)).rgb;
    float3 tr = tex.sample(samp, in.uv + float2( px.x, -px.y)).rgb;
    float3 ml = tex.sample(samp, in.uv + float2(-px.x,   0.0)).rgb;
    float3 mc = tex.sample(samp, in.uv).rgb;
    float3 mr = tex.sample(samp, in.uv + float2( px.x,   0.0)).rgb;
    float3 bl = tex.sample(samp, in.uv + float2(-px.x,  px.y)).rgb;
    float3 bc = tex.sample(samp, in.uv + float2(  0.0,  px.y)).rgb;
    float3 br = tex.sample(samp, in.uv + float2( px.x,  px.y)).rgb;

    float lTL = computePerceptualLuma(tl, u), lTC = computePerceptualLuma(tc, u), lTR = computePerceptualLuma(tr, u);
    float lML = computePerceptualLuma(ml, u), lMC = computePerceptualLuma(mc, u), lMR = computePerceptualLuma(mr, u);
    float lBL = computePerceptualLuma(bl, u), lBC = computePerceptualLuma(bc, u), lBR = computePerceptualLuma(br, u);

    // Sobel gradient
    float gx = (lTR + 2.0 * lMR + lBR) - (lTL + 2.0 * lML + lBL);
    float gy = (lBL + 2.0 * lBC + lBR) - (lTL + 2.0 * lTC + lTR);
    float grad = length(float2(gx, gy));

    float2 dir = grad > 1e-4 ? normalize(float2(gx, gy)) : float2(0.0);
    float3 fwd = tex.sample(samp, clamp(in.uv + dir * px, float2(0.0), float2(1.0))).rgb;
    float3 bwd = tex.sample(samp, clamp(in.uv - dir * px, float2(0.0), float2(1.0))).rgb;

    // Push toward the darker side along gradient for crisp line thinning & restoration
    float lFwd = computePerceptualLuma(fwd, u);
    float lBwd = computePerceptualLuma(bwd, u);
    float3 lineTarget = (lFwd < lBwd) ? fwd : bwd;

    float edgeWeight = clamp(grad * 1.5, 0.0, 1.0);
    float strength = clamp(u.strength > 0.0 ? u.strength : 0.65, 0.0, 1.0);
    float3 sharpened = mc + (mc - 0.5 * (fwd + bwd)) * (0.45 * strength * edgeWeight);
    float3 thinned = mix(sharpened, lineTarget, 0.30 * strength * edgeWeight);

    // Anti-ringing clamp to local 3x3 neighborhood
    float3 minRGB = min(min(min(tl, tc), min(tr, ml)), min(min(mc, mr), min(min(bl, bc), br)));
    float3 maxRGB = max(max(max(tl, tc), max(tr, ml)), max(max(mc, mr), max(max(bl, bc), br)));
    float3 clamped = clamp(thinned, minRGB, maxRGB);

    return float4(clamped, 1.0);
}

// Anime4K HQ second pass: directional refinement and sub-pixel edge crispness
// with conservative anti-ringing clamp.
fragment float4 anime4kRefineFragment(
    VSOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler samp [[sampler(0)]],
    constant PostUniforms &u [[buffer(0)]]
) {
    float2 dims = float2(tex.get_width(), tex.get_height());
    float2 px = 1.0 / max(dims, float2(1.0));

    float3 mc = tex.sample(samp, in.uv).rgb;
    float3 tc = tex.sample(samp, in.uv + float2(  0.0, -px.y)).rgb;
    float3 bc = tex.sample(samp, in.uv + float2(  0.0,  px.y)).rgb;
    float3 ml = tex.sample(samp, in.uv + float2(-px.x,   0.0)).rgb;
    float3 mr = tex.sample(samp, in.uv + float2( px.x,   0.0)).rgb;

    float lTC = computePerceptualLuma(tc, u), lBC = computePerceptualLuma(bc, u);
    float lML = computePerceptualLuma(ml, u), lMR = computePerceptualLuma(mr, u);

    float2 grad = float2(lMR - lML, lBC - lTC);
    float gMag = length(grad);
    float2 dir = gMag > 1e-4 ? (grad / gMag) : float2(0.0);

    // Sample half-pixel along gradient for sub-pixel line reconstruction
    float3 p1 = tex.sample(samp, clamp(in.uv + dir * px * 0.5, float2(0.0), float2(1.0))).rgb;
    float3 p2 = tex.sample(samp, clamp(in.uv - dir * px * 0.5, float2(0.0), float2(1.0))).rgb;

    float3 detail = mc - 0.5 * (p1 + p2);
    float refineAmt = clamp(u.strength > 0.0 ? u.strength : 0.65, 0.0, 1.0) * clamp(gMag * 2.0, 0.0, 1.0);
    float3 refined = mc + detail * (0.55 * refineAmt);

    float3 minRGB = min(mc, min(min(tc, bc), min(ml, mr)));
    float3 maxRGB = max(mc, max(max(tc, bc), max(ml, mr)));
    return float4(clamp(refined, minRGB, maxRGB), 1.0);
}

// AMD FidelityFX Contrast Adaptive Sharpening (CAS) with luma-weighted anti-overshoot.
fragment float4 casFragment(
    VSOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler samp [[sampler(0)]],
    constant PostUniforms &u [[buffer(0)]]
) {
    float2 dims = float2(tex.get_width(), tex.get_height());
    float2 px = 1.0 / max(dims, float2(1.0));

    float3 e = tex.sample(samp, in.uv).rgb;
    float s = clamp(u.strength, 0.0, 1.0);
    if (s <= 1e-4) {
        return float4(e, 1.0);
    }

    float3 a = tex.sample(samp, in.uv + float2(-px.x, -px.y)).rgb;
    float3 b = tex.sample(samp, in.uv + float2(  0.0, -px.y)).rgb;
    float3 c = tex.sample(samp, in.uv + float2( px.x, -px.y)).rgb;
    float3 d = tex.sample(samp, in.uv + float2(-px.x,   0.0)).rgb;
    float3 f = tex.sample(samp, in.uv + float2( px.x,   0.0)).rgb;
    float3 g = tex.sample(samp, in.uv + float2(-px.x,  px.y)).rgb;
    float3 h = tex.sample(samp, in.uv + float2(  0.0,  px.y)).rgb;
    float3 i = tex.sample(samp, in.uv + float2( px.x,  px.y)).rgb;

    // Soft min/max (cross + full 3x3 average)
    float3 mnRGB = min(min(min(d, e), min(f, b)), h);
    float3 mnRGB2 = min(mnRGB, min(min(a, c), min(g, i)));
    mnRGB = 0.5 * (mnRGB + mnRGB2);

    float3 mxRGB = max(max(max(d, e), max(f, b)), h);
    float3 mxRGB2 = max(mxRGB, max(max(a, c), max(g, i)));
    mxRGB = 0.5 * (mxRGB + mxRGB2);

    // Luma-weighted contrast adaptation in working-space perceptual domain (SDR [0,1] and EDR >1.0)
    float lMin = computePerceptualLuma(mnRGB, u);
    float lMax = max(computePerceptualLuma(mxRGB, u), 1e-5);
    float amp = clamp(min(lMin, max(0.0, 2.0 - lMax)) / lMax, 0.0, 1.0);
    amp = sqrt(amp);

    float peak = -1.0 / mix(8.0, 5.0, s);
    float w = amp * peak;

    float rcpWeight = 1.0 / (1.0 + 4.0 * w);
    float3 result = ((b + d + f + h) * w + e) * rcpWeight;

    // Anti-overshoot clamp to neighborhood bounds
    result = clamp(result, max(mnRGB, float3(0.0)), max(mxRGB, float3(0.0)));
    return float4(result, 1.0);
}

// Edge-preserving lightweight 3x3 bilateral spatial denoise in perceptual domain.
fragment float4 denoiseFragment(
    VSOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler samp [[sampler(0)]],
    constant PostUniforms &u [[buffer(0)]]
) {
    float2 dims = float2(tex.get_width(), tex.get_height());
    float2 px = 1.0 / max(dims, float2(1.0));
    float3 center = tex.sample(samp, in.uv).rgb;
    float s = clamp(u.strength, 0.0, 1.0);
    if (s <= 0.001) {
        return float4(center, 1.0);
    }

    float3 centerP = toPerceptualRGB(center, u.lumaScale, u.isLinear);
    float centerLuma = computePerceptualLuma(center, u);
    float sigmaR = mix(0.025, 0.09, s);
    float invTwoSigmaR2 = 0.5 / (sigmaR * sigmaR);

    float3 sum = center;
    float wSum = 1.0;

    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            float2 uv = clamp(in.uv + float2(float(dx), float(dy)) * px, float2(0.0), float2(1.0));
            float3 sampleRGB = tex.sample(samp, uv).rgb;
            float3 sampleP = toPerceptualRGB(sampleRGB, u.lumaScale, u.isLinear);
            float sampleLuma = computePerceptualLuma(sampleRGB, u);
            float lumaDiff = sampleLuma - centerLuma;
            float3 cDiff = sampleP - centerP;
            float rangeDist2 = lumaDiff * lumaDiff + 0.35 * dot(cDiff, cDiff);
            float spatialW = (dx == 0 || dy == 0) ? 0.5 : 0.25;
            float rangeW = exp(-rangeDist2 * invTwoSigmaR2);
            float w = spatialW * rangeW;
            sum += sampleRGB * w;
            wSum += w;
        }
    }

    float3 filtered = sum / max(wSum, 1e-5);
    float blend = mix(0.45, 0.90, s);
    return float4(mix(center, filtered, blend), 1.0);
}

fragment float4 postBlitFragment(
    VSOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    return float4(tex.sample(samp, in.uv).rgb, 1.0);
}
