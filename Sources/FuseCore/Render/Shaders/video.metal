// FuseCore video shaders. Compiled at runtime and specialised with function constants
// (one pipeline per source format / transfer / output mode).
#include <metal_stdlib>
using namespace metal;

constant bool  kPlanar   [[function_constant(0)]];   // 3 textures (Y,U,V) vs 2 (Y, UV)
constant int   kMode     [[function_constant(1)]];   // 0 SDR passthrough, 1 PQ, 2 HLG, 3 SDR->linear, 4 DoVi (IPTPQc2)
constant int   kTonemap  [[function_constant(2)]];   // 0 clip, 1 BT.2390, 2 Hable, 3 Reinhard
constant bool  kAmbient  [[function_constant(3)]];

struct Uniforms {
    float4x4 yuv;     // rgb' = yuv * float4(texel * texScale, 1)
    float4x4 gamut;   // linear source primaries -> output primaries
    float4   p0;      // texScale, srcPeak, srcMin, dstPeak   (nits)
    float4   p1;      // dstMin, sdrWhite, hlgLw, outScale(1.0 output = outScale nits)
    float4   p2;      // scaling and reserved
    float4 hdrKnee;
    float4 hdrAnchors[4];
    float4 eq0;       // brightness, contrast, saturation, gamma
    float4 eq1;       // cosHue, sinHue, active (0/1), reserved
};

struct DoviHDR10ExtUniforms {
    float4 elParams;
    float4 nlqOffset;
    float4 nlqVdrInMax;
    float4 nlqDzSlope;
    float4 nlqDzThresh;
    float4 trim0;
    float4 trim1;
    float4 trim2;
    float4 hdr10pMeta;
    float4 hdr10pWinPeaks;
    float4 hdr10pWin1Bounds;
    float4 hdr10pWin1Knee;
    float4 hdr10pWin1Anchors[4];
    float4 hdr10pWin1Ellipse;
    float4 hdr10pWin1EllipseRot;
    float4 hdr10pWin2Bounds;
    float4 hdr10pWin2Knee;
    float4 hdr10pWin2Anchors[4];
    float4 hdr10pWin2Ellipse;
    float4 hdr10pWin2EllipseRot;
};

struct VSOut { float4 pos [[position]]; float2 uv; };

vertex VSOut quadVertex(uint vid [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    // rect = (x0, y0, x1, y1) in NDC
    float2 p[4] = { float2(rect.x, rect.y), float2(rect.z, rect.y), float2(rect.x, rect.w), float2(rect.z, rect.w) };
    float2 t[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
    VSOut o; o.pos = float4(p[vid], 0, 1); o.uv = t[vid]; return o;
}

struct VideoVertexParams {
    float4 rect;
    int rotation;   // clockwise degrees: 0, 90, 180, 270
    int flipH;
    int flipV;
    int pad2;
};

vertex VSOut videoVertex(uint vid [[vertex_id]], constant VideoVertexParams &vp [[buffer(0)]]) {
    float2 p[4] = { float2(vp.rect.x, vp.rect.y), float2(vp.rect.z, vp.rect.y), float2(vp.rect.x, vp.rect.w), float2(vp.rect.z, vp.rect.w) };
    float2 s = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 0.0 : 1.0);
    if (vp.flipH != 0) s.x = 1.0 - s.x;
    if (vp.flipV != 0) s.y = 1.0 - s.y;
    VSOut o;
    o.pos = float4(p[vid], 0, 1);
    if (vp.rotation == 90)       o.uv = float2(s.y, 1.0 - s.x);
    else if (vp.rotation == 180) o.uv = float2(1.0 - s.x, 1.0 - s.y);
    else if (vp.rotation == 270) o.uv = float2(1.0 - s.y, s.x);
    else                         o.uv = s;
    return o;
}

// ---------- transfer functions ----------
constant float PQ_M1 = 2610.0 / 16384.0;
constant float PQ_M2 = 2523.0 / 4096.0 * 128.0;
constant float PQ_C1 = 3424.0 / 4096.0;
constant float PQ_C2 = 2413.0 / 4096.0 * 32.0;
constant float PQ_C3 = 2392.0 / 4096.0 * 32.0;

inline float3 pq_eotf(float3 e) {   // -> nits
    float3 p = pow(max(e, 0.0), 1.0 / PQ_M2);
    return 10000.0 * pow(max(p - PQ_C1, 0.0) / (PQ_C2 - PQ_C3 * p), 1.0 / PQ_M1);
}
inline float pq_oetf1(float nits) {
    float y = pow(max(nits, 0.0) / 10000.0, PQ_M1);
    return pow((PQ_C1 + PQ_C2 * y) / (1.0 + PQ_C3 * y), PQ_M2);
}
inline float pq_eotf1(float e) {
    float p = pow(max(e, 0.0), 1.0 / PQ_M2);
    return 10000.0 * pow(max(p - PQ_C1, 0.0) / (PQ_C2 - PQ_C3 * p), 1.0 / PQ_M1);
}

constant float HLG_A = 0.17883277;
constant float HLG_B = 0.28466892;
constant float HLG_C = 0.55991073;

inline float3 hlg_inv_oetf(float3 e) {  // -> scene linear [0,1]
    float3 lo = e * e / 3.0;
    float3 hi = (exp((e - HLG_C) / HLG_A) + HLG_B) / 12.0;
    return select(hi, lo, e <= 0.5);
}

inline float3 hlg_ootf(float3 s, float lw) {  // scene linear -> display nits (BT.2100, bt2020 luma)
    float gamma = 1.2 + 0.42 * log10(lw / 1000.0);
    float ys = dot(s, float3(0.2627, 0.6780, 0.0593));
    return lw * pow(max(ys, 1e-6), gamma - 1.0) * s;
}

// ---------- tone mapping (luminance-preserving on maxRGB) ----------
inline float bt2390(float nits, float srcPeak, float srcMin, float dstPeak, float dstMin) {
    float lb = pq_oetf1(srcMin), lw = pq_oetf1(srcPeak);
    float lmin = pq_oetf1(dstMin), lmax = pq_oetf1(dstPeak);
    float e = (pq_oetf1(nits) - lb) / max(lw - lb, 1e-6);
    float minL = (lmin - lb) / max(lw - lb, 1e-6);
    float maxL = (lmax - lb) / max(lw - lb, 1e-6);
    // BT.2390 uses ks = 1.5*maxL - 0.5, i.e. start slope / rise = 3 — the Fritsch–Carlson monotonicity limit — which
    // forces a zero end slope: the last ~5% of the source range (e.g. 780–1000 nit on a 203-nit target) all lands within
    // one output code. Start the knee a hair earlier and spend the freed budget on a small end slope (β = 0.25 of the
    // rise; α² + β² = 9 keeps it monotonic), so highlights next to the mastering peak keep their gradation. Larger β
    // darkens the mid-tones on SDR targets (β = 1: 197 -> 143 nit vs 157); 0.25 costs ~1% there.
    const float beta = 0.25, alpha = 2.9895652;   // sqrt(9 - beta^2)
    float ks = (alpha * maxL - 1.0) / (alpha - 1.0);
    float e2 = e;
    if (e > ks) {
        float t = min((e - ks) / max(1.0 - ks, 1e-6), 1.0);   // above the mastering peak: hold at the display peak
        float t2 = t * t, t3 = t2 * t;
        e2 = (2 * t3 - 3 * t2 + 1) * ks + (t3 - 2 * t2 + t) * (1 - ks) + (-2 * t3 + 3 * t2) * maxL + (t3 - t2) * beta * (maxL - ks);
    }
    e2 = e2 + minL * pow(max(1.0 - e2, 0.0), 4.0);
    return pq_eotf1(e2 * (lw - lb) + lb);
}

inline float hable_f(float x) {
    const float A = 0.15, B = 0.50, C = 0.10, D = 0.20, E = 0.02, F = 0.30;
    return ((x * (A * x + C * B) + D * E) / (x * (A * x + B) + D * F)) - E / F;
}

inline float tonemap_bezier(float nits, float srcPeak, float dstPeak, float4 knee, constant float4 *anchors) {
    float x = saturate(nits / max(srcPeak, 1.0));
    float kx = knee.x, ky = knee.y;
    if (x <= kx) return dstPeak * x * ky / max(kx, 1e-6);
    float t = (x - kx) / max(1.0 - kx, 1e-6);
    int n = min(15, int(knee.z)); float p[17]; p[0] = 0.0;
    for (int i = 0; i < n; i++) p[i + 1] = anchors[i / 4][i % 4];
    p[n + 1] = 1.0;
    for (int count = n + 1; count > 0; count--) for (int i = 0; i < count; i++) p[i] = mix(p[i], p[i + 1], t);
    return dstPeak * (ky + (1.0 - ky) * p[0]);
}

inline float window_blend(float2 uv, float4 b, float4 ellipse, float4 ellipseRot, float aspect) {
    if (uv.x < b.x || uv.x > b.z || uv.y < b.y || uv.y > b.w) return 0.0;
    float edge = 0.02;
    float wx0 = (b.x <= 1e-4) ? 1.0 : smoothstep(b.x, b.x + edge, uv.x);
    float wx1 = (b.z >= 1.0 - 1e-4) ? 1.0 : smoothstep(b.z, b.z - edge, uv.x);
    float wy0 = (b.y <= 1e-4) ? 1.0 : smoothstep(b.y, b.y + edge, uv.y);
    float wy1 = (b.w >= 1.0 - 1e-4) ? 1.0 : smoothstep(b.w, b.w - edge, uv.y);
    float rectW = wx0 * wx1 * wy0 * wy1;
    if (ellipse.z > 1e-5 && ellipse.w > 1e-5) {
        float safeAspect = aspect > 1e-4 ? aspect : 1.0;
        float2 d = uv - ellipse.xy;
        float2 dIso = float2(d.x * safeAspect, d.y);
        float rx = dIso.x * ellipseRot.x + dIso.y * ellipseRot.y;
        float ry = -dIso.x * ellipseRot.y + dIso.y * ellipseRot.x;
        float majorIso = ellipse.z * safeAspect;
        float minorIso = ellipse.w;
        float dist = length(float2(rx / max(majorIso, 1e-5), ry / max(minorIso, 1e-5)));
        if (dist >= 1.0) return 0.0;
        float inner = clamp(ellipseRot.z, 0.0, 0.99);
        float ellW = (dist <= inner) ? 1.0 : smoothstep(1.0, inner, dist);
        return rectW * ellW;
    }
    return rectW;
}

inline float tonemap1(float nits, constant Uniforms &u) {
    float srcPeak = u.p0.y, srcMin = u.p0.z, dstPeak = u.p0.w, dstMin = u.p1.x;
    if (u.hdrKnee.w > 0.5 && kTonemap != 0) {
        return tonemap_bezier(nits, srcPeak, dstPeak, u.hdrKnee, u.hdrAnchors);
    }
    if (srcPeak <= dstPeak || kTonemap == 0) return min(nits, dstPeak);
    if (kTonemap == 1) return bt2390(nits, srcPeak, srcMin, dstPeak, dstMin);
    float x = nits / dstPeak, peak = srcPeak / dstPeak;
    if (kTonemap == 2) return dstPeak * hable_f(x * 2.0) / hable_f(peak * 2.0);
    return dstPeak * x * (1.0 + x / (peak * peak)) / (1.0 + x);   // extended Reinhard
}

inline float2 tonemap1_ext_sat(float nits, constant Uniforms &u, constant DoviHDR10ExtUniforms &ext, float2 uv) {
    float p0 = (u.hdrKnee.w > 0.5 && ext.hdr10pWinPeaks.x > 0.0) ? ext.hdr10pWinPeaks.x : u.p0.y;
    float m0 = (u.hdrKnee.w > 0.5 && kTonemap != 0)
        ? tonemap_bezier(nits, p0, u.p0.w, u.hdrKnee, u.hdrAnchors)
        : tonemap1(nits, u);
    float sat0 = (u.hdrKnee.w > 0.5 && ext.hdr10pMeta.w > 0.0) ? ext.hdr10pMeta.w : 1.0;

    float mapped = m0;
    float satWeight = sat0;
    float blendDenom = 1.0;
    float blendMapped = m0;
    float blendSat = sat0;

    if (kTonemap != 0) {
        float frameAspect = ext.hdr10pWinPeaks.w > 1e-4 ? ext.hdr10pWinPeaks.w : 1.0;
        if (ext.hdr10pWin1Knee.x > 0.0) {
            float w1 = window_blend(uv, ext.hdr10pWin1Bounds, ext.hdr10pWin1Ellipse, ext.hdr10pWin1EllipseRot, frameAspect);
            if (w1 > 0.0) {
                float p1 = ext.hdr10pWinPeaks.y > 0.0 ? ext.hdr10pWinPeaks.y : u.p0.y;
                float m1 = tonemap_bezier(nits, p1, u.p0.w, ext.hdr10pWin1Knee, ext.hdr10pWin1Anchors);
                float s1 = ext.hdr10pWin1Knee.w > 0.0 ? ext.hdr10pWin1Knee.w : 1.0;
                if (ext.hdr10pMeta.y > 0.5) {
                    mapped = mix(mapped, m1, w1);
                    satWeight = mix(satWeight, s1, w1);
                    blendDenom = 1.0;
                    blendMapped = mapped;
                    blendSat = satWeight;
                } else {
                    blendMapped += m1 * w1;
                    blendSat += s1 * w1;
                    blendDenom += w1;
                    mapped = blendMapped / blendDenom;
                    satWeight = blendSat / blendDenom;
                }
            }
        }
        if (ext.hdr10pWin2Knee.x > 0.0) {
            float w2 = window_blend(uv, ext.hdr10pWin2Bounds, ext.hdr10pWin2Ellipse, ext.hdr10pWin2EllipseRot, frameAspect);
            if (w2 > 0.0) {
                float p2 = ext.hdr10pWinPeaks.z > 0.0 ? ext.hdr10pWinPeaks.z : u.p0.y;
                float m2 = tonemap_bezier(nits, p2, u.p0.w, ext.hdr10pWin2Knee, ext.hdr10pWin2Anchors);
                float s2 = ext.hdr10pWin2Knee.w > 0.0 ? ext.hdr10pWin2Knee.w : 1.0;
                if (ext.hdr10pMeta.z > 0.5) {
                    mapped = mix(mapped, m2, w2);
                    satWeight = mix(satWeight, s2, w2);
                } else {
                    blendMapped += m2 * w2;
                    blendSat += s2 * w2;
                    blendDenom += w2;
                    mapped = blendMapped / blendDenom;
                    satWeight = blendSat / blendDenom;
                }
            }
        }
    }
    return float2(mapped, satWeight);
}

inline float tonemap1_ext(float nits, constant Uniforms &u, constant DoviHDR10ExtUniforms &ext, float2 uv) {
    return tonemap1_ext_sat(nits, u, ext, uv).x;
}

// BT.2100 ICtCp: tone-map intensity only, scale chroma (BT.2390 §5.4) — avoids the hue/saturation shifts of maxRGB.
constant float3x3 LMS_FROM_2020 = float3x3(float3(0.4121093750, 0.1667480469, 0.0241699219), float3(0.5239257812, 0.7204589844, 0.0754394531), float3(0.0639648438, 0.1127929688, 0.9003906250));
constant float3x3 RGB2020_FROM_LMS = float3x3(float3(3.4366066943, -0.7913295556, -0.0259498997), float3(-2.5064521187, 1.9836004518, -0.0989137147), float3(0.0698454243, -0.1922708962, 1.1248636144));

inline float3 pq_oetf3(float3 nits) { return float3(pq_oetf1(nits.x), pq_oetf1(nits.y), pq_oetf1(nits.z)); }

inline float3 tonemap(float3 rgb, constant Uniforms &u, constant DoviHDR10ExtUniforms &ext, float2 uv) {   // rgb: linear BT.2020 nits
    bool hasHDR10Plus = (u.hdrKnee.w > 0.5) || (ext.hdr10pWin1Knee.x > 0.0) || (ext.hdr10pWin2Knee.x > 0.0);
    if ((u.p0.y <= u.p0.w && !hasHDR10Plus) || kTonemap == 0) return min(rgb, u.p0.w);
    float3 lmsP = pq_oetf3(max(LMS_FROM_2020 * rgb, 0.0));
    float I = 0.5 * (lmsP.x + lmsP.y);
    float ct = dot(lmsP, float3(6610.0, -13613.0, 7003.0)) / 4096.0;
    float cp = dot(lmsP, float3(17933.0, -17390.0, -543.0)) / 4096.0;
    float2 tm = tonemap1_ext_sat(pq_eotf1(I), u, ext, uv);
    float I2 = pq_oetf1(tm.x);
    float sat = (I > 1e-6 && I2 > 1e-6 ? min(I / I2, I2 / I) : 1.0) * tm.y;
    ct *= sat; cp *= sat;
    float3 lmsP2 = float3(I2 + 0.008609037 * ct + 0.111029625 * cp,
                          I2 - 0.008609037 * ct - 0.111029625 * cp,
                          I2 + 0.560031336 * ct - 0.320627175 * cp);
    return RGB2020_FROM_LMS * pq_eotf(lmsP2);
}

inline float pivoted_scurve(float v, float pivot) {
    float p = clamp(pivot, 0.05, 0.95);
    float u = (v < p) ? (0.5 * (v / p)) : (0.5 + 0.5 * ((v - p) / (1.0 - p)));
    float s = u * u * (3.0 - 2.0 * u);
    return (s < 0.5) ? (s * 2.0 * p) : (p + (s - 0.5) * 2.0 * (1.0 - p));
}

inline float3 apply_dovi_trim(float3 rgb, constant DoviHDR10ExtUniforms &ext, float dstPeak) {
    if (ext.trim0.x < 0.5) return rgb;
    float3 lmsP = pq_oetf3(max(LMS_FROM_2020 * rgb, 0.0));
    float I = 0.5 * (lmsP.x + lmsP.y);
    float ct = dot(lmsP, float3(6610.0, -13613.0, 7003.0)) / 4096.0;
    float cp = dot(lmsP, float3(17933.0, -17390.0, -543.0)) / 4096.0;
    float gain = 1.0 + ext.trim0.y * 0.5;
    float lift = ext.trim0.z * 0.2;
    float gamma = clamp(1.0 - ext.trim0.w * 0.5, 0.25, 2.5);
    float l1MinPQ = ext.trim2.y;
    float l1AvgPQ = ext.trim2.z;
    float l1MaxPQ = max(ext.trim2.w, l1MinPQ + 1e-4);
    float pivot = (l1AvgPQ > l1MinPQ + 1e-3 && l1AvgPQ < l1MaxPQ)
        ? clamp((l1AvgPQ - l1MinPQ) / max(l1MaxPQ - l1MinPQ, 1e-4), 0.15, 0.85)
        : 0.5;
    float I2 = pow(saturate(l1MinPQ + max(I - l1MinPQ, 0.0) * gain + lift), gamma);
    if (abs(ext.trim1.w) > 1e-4) {
        float s = pivoted_scurve(I2, pivot);
        I2 = saturate(mix(I2, s, clamp(ext.trim1.w, -0.5, 0.5)));
    }
    float chromaScale = max(0.0, 1.0 + ext.trim1.x * 0.5) * max(0.0, 1.0 + ext.trim1.y * 0.5);
    ct *= chromaScale; cp *= chromaScale;
    float3 lmsP2 = float3(I2 + 0.008609037 * ct + 0.111029625 * cp,
                          I2 - 0.008609037 * ct - 0.111029625 * cp,
                          I2 + 0.560031336 * ct - 0.320627175 * cp);
    float3 outRGB = RGB2020_FROM_LMS * pq_eotf(lmsP2);
    float msWeight = clamp(ext.trim1.z, -0.5, 1.0);
    if (abs(msWeight) > 1e-4) {
        float3 rgbPQ = pq_oetf3(max(rgb, 0.0));
        float maxC = max(max(rgbPQ.r, rgbPQ.g), rgbPQ.b);
        float maxC2 = pow(saturate(l1MinPQ + max(maxC - l1MinPQ, 0.0) * gain + lift), gamma);
        if (abs(ext.trim1.w) > 1e-4) {
            float s = pivoted_scurve(maxC2, pivot);
            maxC2 = saturate(mix(maxC2, s, clamp(ext.trim1.w, -0.5, 0.5)));
        }
        float ratio = maxC > 1e-5 ? pq_eotf1(maxC2) / max(pq_eotf1(maxC), 1e-5) : 1.0;
        float3 msRGB = rgb * ratio;
        outRGB = max(mix(outRGB, msRGB, msWeight), 0.0);
    }
    float clipCeiling = dstPeak * clamp(1.0 + ext.trim2.x * 0.5, 0.25, 2.0);
    return clamp(outRGB, 0.0, clipCeiling);
}

// Perceptual-ish gamut compression: desaturate toward luminance until all channels are >= 0, then soft-limit.
inline float3 gamut_compress(float3 rgb, float peak) {
    float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
    if (y <= 0) return max(rgb, 0.0);
    float mn = min(min(rgb.r, rgb.g), rgb.b);
    if (mn < 0) rgb = y + (rgb - y) * (y / (y - mn));
    float mx = max(max(rgb.r, rgb.g), rgb.b);
    if (mx > peak) {
        // mostly hue-preserving scale, with a little desaturation so saturated highlights don't go dull
        float3 scaled = rgb * (peak / mx);
        float ys = dot(scaled, float3(0.2126, 0.7152, 0.0722));
        rgb = mix(scaled, float3(ys) + (scaled - ys) * 0.85, 0.5);
    }
    return clamp(rgb, 0.0, peak);
}

// ---------- Dolby Vision (single-layer P5 / P8.x) RPU reconstruction ----------
struct DoviComp {
    float4 pivots[3];
    float4 header;         // x = number of pieces
    float4 method[2];      // per piece: 0 polynomial, 1 MMR
    float4 poly[8];        // c0, c1, c2
    float4 mmrHead[8];     // order, constant
    float4 mmr[48];        // 8 pieces * (3 orders * 8) coefficients (7 used per order)
};
struct DoviParams {
    float4x4 ycc2rgb;
    float4 offset;
    float4x4 lms2rgb;
    float4 peak;
    DoviComp comp[3];
};

inline float dovi_reshape(float s, float3 ycc, constant DoviComp &c) {
    int pieces = int(c.header.x);
    int i = 0;
    for (int k = 1; k < pieces; k++) { if (s >= c.pivots[k / 4][k % 4]) i = k; }
    float v;
    if (c.method[i / 4][i % 4] < 0.5) {
        float3 p = c.poly[i].xyz;
        v = p.x + p.y * s + p.z * s * s;
    } else {
        float order = c.mmrHead[i].x;
        v = c.mmrHead[i].y;
        float y = ycc.x, u = ycc.y, w = ycc.z;
        float terms[7] = { y, u, w, y * u, y * w, u * w, y * u * w };
        for (int o = 0; o < 3; o++) {
            if (float(o) >= order) break;
            for (int k = 0; k < 7; k++) {
                int idx = i * 24 + o * 8 + k;
                v += c.mmr[idx / 4][idx % 4] * pow(terms[k], float(o + 1));
            }
        }
    }
    return clamp(v, 0.0, 1.0);
}

inline float3 dovi_to_nits(float3 ycc, float2 uv, constant DoviParams &d, constant DoviHDR10ExtUniforms &ext,
                             texture2d<float> el0, texture2d<float> el1, sampler s) {
    float3 r = float3(dovi_reshape(ycc.x, ycc, d.comp[0]), dovi_reshape(ycc.y, ycc, d.comp[1]), dovi_reshape(ycc.z, ycc, d.comp[2]));
    if (ext.elParams.x > 0.5) {
        float3 el = float3(el0.sample(s, uv).r, el1.sample(s, uv).rg) * ext.elParams.y;
        float elMax = max(ext.elParams.z, 255.0);
        float3 elCode = round(el * elMax);
        float3 dq = elCode - ext.nlqOffset.xyz;
        float3 mag = max(abs(dq) - 0.5, 0.0) * ext.nlqDzSlope.xyz + ext.nlqDzThresh.xyz;
        float3 residual = select(float3(0.0), sign(dq) * min(mag, ext.nlqVdrInMax.xyz), abs(dq) > 0.001);
        r = clamp(r + residual, 0.0, 1.0);
    }
    float3 lmsP = (d.ycc2rgb * float4(r - d.offset.xyz, 0.0)).rgb;   // PQ-encoded LMS
    float3 lms = pq_eotf(saturate(lmsP));                            // nits
    return max((d.lms2rgb * float4(lms, 0.0)).rgb, 0.0);             // linear BT.2020 nits
}

// ---------- sampling ----------
inline float lanczos3(float x) {
    x = abs(x);
    if (x < 1e-5) return 1.0;
    if (x >= 3.0) return 0.0;
    return sin(M_PI_F * x) * sin(M_PI_F * x / 3.0) / (M_PI_F * M_PI_F * x * x / 3.0);
}
inline float4 resample(texture2d<float> tex, float2 uv, sampler s, bool highQuality) {
    if (!highQuality) return tex.sample(s, uv);
    float2 size = float2(tex.get_width(), tex.get_height());
    float2 point = uv * size - 0.5, base = floor(point), f = point - base;
    float4 value = 0.0; float weight = 0.0;
    for (int y = -2; y <= 3; y++) for (int x = -2; x <= 3; x++) {
        float w = lanczos3(float(x) - f.x) * lanczos3(float(y) - f.y);
        value += tex.sample(s, (base + float2(x, y) + 0.5) / size) * w; weight += w;
    }
    return value / max(weight, 1e-6);
}
inline float3 sampleYUV(float2 uv, texture2d<float> t0, texture2d<float> t1, texture2d<float> t2, sampler s, bool highQuality) {
    float y = resample(t0, uv, s, highQuality).r;
    float2 c = kPlanar ? float2(resample(t1, uv, s, highQuality).r, resample(t2, uv, s, highQuality).r) : resample(t1, uv, s, highQuality).rg;
    return float3(y, c);
}

inline float3 apply_eq(float3 rgb, float4 eq0, float4 eq1) {
    if (eq1.z < 0.5) return rgb;
    float3 c = (rgb - 0.5) * eq0.y + 0.5 + eq0.x;
    c = pow(max(c, 0.0), 1.0 / max(eq0.w, 0.05));
    float y = dot(c, float3(0.2126, 0.7152, 0.0722));
    float3 chroma = c - y;
    float3 k = float3(0.57735027);
    float3 rot = chroma * eq1.x + cross(k, chroma) * eq1.y + k * dot(k, chroma) * (1.0 - eq1.x);
    return max(float3(y) + rot * eq0.z, 0.0);
}

fragment float4 videoFragment(VSOut in [[stage_in]],
                              texture2d<float> t0 [[texture(0)]],
                              texture2d<float> t1 [[texture(1)]],
                              texture2d<float> t2 [[texture(2)]],
                              texture2d<float> el0 [[texture(3)]],
                              texture2d<float> el1 [[texture(4)]],
                              constant Uniforms &u [[buffer(0)]],
                              constant DoviParams &dovi [[buffer(1)]],
                              constant DoviHDR10ExtUniforms &ext [[buffer(2)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 x = sampleYUV(in.uv, t0, t1, t2, s, u.p2.y > 0.5) * u.p0.x;
    float3 rgbp = (u.yuv * float4(x, 1.0)).rgb;          // non-linear R'G'B'
    if (kMode == 0) {
        float3 out0 = saturate(rgbp);
        if (u.eq1.z > 0.5) out0 = saturate(apply_eq(out0, u.eq0, u.eq1));
        return float4(out0, 1.0);                        // SDR passthrough: tag layer with source colorspace
    }

    float3 nits;
    if (kMode == 4) nits = dovi_to_nits(x, in.uv, dovi, ext, el0, el1, s);
    else if (kMode == 1) nits = pq_eotf(saturate(rgbp));
    else if (kMode == 2) nits = hlg_ootf(hlg_inv_oetf(saturate(rgbp)), u.p1.z);
    else nits = pow(saturate(rgbp), 2.4) * u.p1.y;       // SDR (BT.1886) -> nits at sdrWhite

    if (kMode != 3) nits = tonemap(nits, u, ext, in.uv);
    if (kMode == 4) nits = apply_dovi_trim(nits, ext, u.p0.w);
    float3 lin = (u.gamut * float4(nits, 0.0)).rgb;      // -> output primaries (709 for SDR displays, P3 for EDR)
    lin = gamut_compress(lin, u.p0.w);
    float3 out = lin / u.p1.w;                           // extended linear: 1.0 = outScale nits
    if (u.eq1.z > 0.5) {
        float peak = max(max(out.r, max(out.g, out.b)), 1.0);
        float3 norm = pow(saturate(out / peak), 1.0 / 2.2);
        norm = saturate(apply_eq(norm, u.eq0, u.eq1));
        out = pow(norm, 2.2) * peak;
    }
    return float4(out, 1.0);
}

// Subtitle / OSD overlay: premultiplied RGBA bitmap scaled by `gain` (for HDR reference white).
fragment float4 overlayFragment(VSOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                                constant float &gain [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 c = tex.sample(s, in.uv);
    return float4(c.rgb * gain, c.a);
}

// ---------- subtitles: instanced quads sampling an R8 alpha atlas (libass) or RGBA textures (bitmap subs) ----------
struct SubQuad { float4 rect; float4 uv; float4 color; };   // rect: NDC x0,y0,x1,y1 ; uv: u0,v0(top),u1,v1(bottom)
struct SubUniforms { float4x4 gamut; float4 p; };          // p.x = linear output (0/1), p.y = gain (output units)
struct SubVSOut { float4 pos [[position]]; float2 uv; float4 color; };

vertex SubVSOut subVertex(uint vid [[vertex_id]], uint iid [[instance_id]], const device SubQuad *quads [[buffer(0)]]) {
    SubQuad q = quads[iid];
    float2 p = float2((vid & 1) ? q.rect.z : q.rect.x, (vid & 2) ? q.rect.w : q.rect.y);
    float2 t = float2((vid & 1) ? q.uv.z : q.uv.x, (vid & 2) ? q.uv.y : q.uv.w);
    SubVSOut o; o.pos = float4(p, 0, 1); o.uv = t; o.color = q.color; return o;
}

inline float3 subColor(float3 c, constant SubUniforms &u) {
    if (u.p.x < 0.5) return c;
    float3 lin = pow(c, 2.2);                       // sRGB-ish -> linear
    return (u.gamut * float4(lin, 0)).rgb * u.p.y;  // to output primaries, scaled to subtitle brightness
}

fragment float4 subAlphaFragment(SubVSOut in [[stage_in]], texture2d<float> atlas [[texture(0)]], constant SubUniforms &u [[buffer(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    float a = atlas.sample(s, in.uv).r * in.color.a;
    return float4(subColor(in.color.rgb, u) * a, a);
}

fragment float4 subRGBAFragment(SubVSOut in [[stage_in]], texture2d<float> tex [[texture(0)]], constant SubUniforms &u [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 c = tex.sample(s, in.uv);                // premultiplied
    if (c.a <= 0) return float4(0);
    return float4(subColor(c.rgb / c.a, u) * c.a, c.a);
}
