// FuseCore video shaders. Compiled at runtime and specialised with function constants
// (one pipeline per source format / transfer / output mode).
#include <metal_stdlib>
using namespace metal;

constant bool  kPlanar   [[function_constant(0)]];   // 3 textures (Y,U,V) vs 2 (Y, UV)
constant int   kMode     [[function_constant(1)]];   // 0 SDR passthrough/gamut, 1 PQ, 2 HLG, 3 SDR->linear, 4 DoVi (IPTPQc2)
constant int   kTonemap  [[function_constant(2)]];   // 0 clip, 1 BT.2390, 2 Hable, 3 Reinhard, 4 Spline, 5 Apple CAEDRMetadata passthrough
constant bool  kAmbient  [[function_constant(3)]];

struct Uniforms {
    float4x4 yuv;     // rgb' = yuv * float4(texel * texScale, 1)  (or normalized Yc',Cbc',Crc' for BT.2020 CL)
    float4x4 gamut;   // linear source primaries -> output primaries
    float4   p0;      // texScale, srcPeak, srcMin, dstPeak   (nits)
    float4   p1;      // dstMin, sdrWhite, hlgLw, outScale(1.0 output = outScale nits)
    float4   p2;      // ditherScale (0 or 1/255), lanczos (0/1), sceneAvgPQ (0=unknown), hdr10pTargetDisplayNits (0=unspecified)
    float4   hdrKnee;
    float4   hdrAnchors[4];
    float4   eq0;     // brightness, contrast, saturation, gamma
    float4   eq1;     // cosHue, sinHue, active (0/1), sdrGamutConvert (0/1)
    float4   chroma;  // chromaOffset.x, chromaOffset.y, chromaScale.x, chromaScale.y
    float4   srcLuma; // srcLuma.r, srcLuma.g, srcLuma.b, decodeFlags (bit0=BT.2020 CL, bit1=srcIsBT2020)
    float4   outLuma; // outLuma.r, outLuma.g, outLuma.b, srcTransferCode (0=sRGB/709, 1=linear, 2=SMPTE428/DCI2.6)
    float4   hdrOpt;  // x = shadowLift [0..1], y = hdrLinearGain (1.0 neutral), z = isSystemHLG (0/1), w = reserved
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
    float4 sourceUV; // xy offset, zw scale in source sampling coordinates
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
    o.uv = vp.sourceUV.xy + o.uv * vp.sourceUV.zw;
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

inline float3 srgb_to_linear(float3 c) {
    float3 x = saturate(c);
    float3 lo = x / 12.92;
    float3 hi = pow((x + 0.055) / 1.055, 2.4);
    return select(hi, lo, x <= 0.04045);
}

inline float3 linear_to_srgb(float3 l) {
    float3 x = max(l, 0.0);
    float3 lo = x * 12.92;
    float3 hi = 1.055 * pow(x, 1.0 / 2.4) - 0.055;
    return select(hi, lo, x <= 0.0031308);
}

constant float HLG_A = 0.17883277;
constant float HLG_B = 0.28466892;
constant float HLG_C = 0.55991073;

inline float3 hlg_inv_oetf(float3 e) {  // -> scene linear [0,1]
    float3 lo = e * e / 3.0;
    float3 hi = (exp((e - HLG_C) / HLG_A) + HLG_B) / 12.0;
    return select(hi, lo, e <= 0.5);
}

inline float3 hlg_ootf(float3 s, float lw, float3 srcLuma) {  // scene linear -> display nits (BT.2100)
    float gamma = 1.2 + 0.42 * log10(max(lw, 1.0) / 1000.0);
    float ys = dot(s, srcLuma);
    float scale = ys > 0.0 ? lw * pow(ys, gamma - 1.0) : 0.0;
    return scale * s;
}

// ---------- tone mapping ----------
inline float bt2390(float nits, float srcPeak, float srcMin, float dstPeak, float dstMin) {
    if (srcPeak <= dstPeak) return min(nits, dstPeak);
    float lb = pq_oetf1(srcMin), lw = pq_oetf1(srcPeak);
    float lmin = pq_oetf1(dstMin), lmax = pq_oetf1(dstPeak);
    float e = (pq_oetf1(nits) - lb) / max(lw - lb, 1e-6);
    float minL = (lmin - lb) / max(lw - lb, 1e-6);
    float maxL = (lmax - lb) / max(lw - lb, 1e-6);
    // Start knee slightly earlier so end slope beta = 0.25 preserves highlight gradation near mastering peak
    // while keeping Fritsch–Carlson monotonicity (alpha^2 + beta^2 = 9).
    const float beta = 0.25, alpha = 2.9895652;   // sqrt(9 - beta^2)
    float ks = (alpha * maxL - 1.0) / (alpha - 1.0);
    float e2 = e;
    if (e > ks) {
        float t = min((e - ks) / max(1.0 - ks, 1e-6), 1.0);
        float t2 = t * t, t3 = t2 * t;
        e2 = (2 * t3 - 3 * t2 + 1) * ks + (t3 - 2 * t2 + t) * (1 - ks) + (-2 * t3 + 3 * t2) * maxL + (t3 - t2) * beta * (maxL - ks);
    }
    e2 = e2 + minL * pow(max(1.0 - e2, 0.0), 4.0);
    return pq_eotf1(e2 * (lw - lb) + lb);
}

inline float inv_bt2020_oetf(float e) {
    const float a = 1.09929682680944;
    const float b = 0.018053968510807;
    float x = max(e, 0.0);
    return x < 4.5 * b ? x / 4.5 : pow((x + a - 1.0) / a, 1.0 / 0.45);
}

inline float bt2020_oetf(float l) {
    const float a = 1.09929682680944;
    const float b = 0.018053968510807;
    float x = max(l, 0.0);
    return x < b ? 4.5 * x : a * pow(x, 0.45) - (a - 1.0);
}

// ITU-R BT.2020 / BT.2380 Constant Luminance (CL) decoding: reconstructs R', B' with asymmetric
// chroma scale factors, solves linear G from Yc, and re-encodes G' via BT.2020 OETF.
inline float3 bt2020_cl_to_rgbp(float3 ycc) {
    float yc = clamp(ycc.x, 0.0, 1.0);
    float cbc = ycc.y, crc = ycc.z;
    float bp = clamp(yc + (cbc <= 0.0 ? cbc * 1.9404 : cbc * 1.5816), 0.0, 1.0);
    float rp = clamp(yc + (crc <= 0.0 ? crc * 1.7184 : crc * 0.9936), 0.0, 1.0);
    float yLin = inv_bt2020_oetf(yc);
    float rLin = inv_bt2020_oetf(rp);
    float bLin = inv_bt2020_oetf(bp);
    float gLin = max((yLin - 0.2627 * rLin - 0.0593 * bLin) / 0.6780, 0.0);
    return float3(rp, bt2020_oetf(gLin), bp);
}

// Single-pivot C^1-continuous monotonic cubic Hermite spline in PQ space.
// Converges smoothly to exact identity as dstPeak -> srcPeak (zero jump across S=D), adapts its knee
// to scene average PQ brightness, and jointly clamps the shared pivot tangent via Fritsch-Carlson.
inline float tonemap_spline(float nits, float srcPeak, float srcMin, float dstPeak, float dstMin, float sceneAvgPQ) {
    if (srcPeak <= dstPeak) return min(nits, dstPeak);
    float lb = pq_oetf1(srcMin), lw = pq_oetf1(srcPeak);
    float lmin = pq_oetf1(dstMin), lmax = pq_oetf1(dstPeak);
    float spanIn = max(lw - lb, 1e-6);
    float spanOut = max(lmax - lmin, 1e-6);
    float comp = clamp(1.0 - spanOut / spanIn, 0.0, 1.0);
    if (comp <= 1e-5) return min(nits, dstPeak);
    float x = clamp(pq_oetf1(nits), lb, lw);

    float avgPQ = (sceneAvgPQ > lb + 1e-4 && sceneAvgPQ < lw - 1e-4) ? sceneAvgPQ : mix(lb, lw, 0.4);
    float srcPivot = clamp(avgPQ, mix(lb, lw, 0.15), mix(lb, lw, 0.75));
    float pFrac = (srcPivot - lb) / spanIn;
    float desiredMid = min(srcPivot - lb, spanOut * (1.0 - 0.22 * comp));
    float linearMid = pFrac * spanOut;
    float dstPivot = lmin + mix(linearMid, desiredMid, smoothstep(0.0, 0.15, comp));
    dstPivot = clamp(dstPivot, mix(lmin, lmax, 0.05), mix(lmin, lmax, 0.92));

    float dx0 = max(srcPivot - lb, 1e-6), dy0 = max(dstPivot - lmin, 0.0);
    float dx1 = max(lw - srcPivot, 1e-6), dy1 = max(lmax - dstPivot, 0.0);
    float sec0 = dy0 / dx0;
    float sec1 = dy1 / dx1;

    float blend = smoothstep(0.0, 0.20, comp);
    float mStart = mix(sec0, min(1.0, 1.15 * sec0), blend);
    float mPivot = mix(0.5 * (sec0 + sec1), min(sec0, sec1), blend);
    float mEnd   = mix(sec1, 0.25 * sec1, blend);

    // Joint Fritsch-Carlson circle clamping on both segments sharing mPivot: guarantees C^1 continuity and monotonicity.
    if (sec0 > 1e-6) {
        float r0 = length(float2(mStart / sec0, mPivot / sec0));
        if (r0 > 2.98) { float k0 = 2.98 / r0; mStart *= k0; mPivot *= k0; }
    } else { mStart = 0.0; mPivot = 0.0; }
    if (sec1 > 1e-6) {
        float r1 = length(float2(mPivot / sec1, mEnd / sec1));
        if (r1 > 2.98) { float k1 = 2.98 / r1; mPivot *= k1; mEnd *= k1; }
    } else { mPivot = 0.0; mEnd = 0.0; }

    float y;
    if (x <= srcPivot) {
        float t = clamp((x - lb) / dx0, 0.0, 1.0);
        float t2 = t * t, t3 = t2 * t;
        y = (2.0 * t3 - 3.0 * t2 + 1.0) * lmin + (t3 - 2.0 * t2 + t) * dx0 * mStart
          + (-2.0 * t3 + 3.0 * t2) * dstPivot + (t3 - t2) * dx0 * mPivot;
    } else {
        float t = clamp((x - srcPivot) / dx1, 0.0, 1.0);
        float t2 = t * t, t3 = t2 * t;
        y = (2.0 * t3 - 3.0 * t2 + 1.0) * dstPivot + (t3 - 2.0 * t2 + t) * dx1 * mPivot
          + (-2.0 * t3 + 3.0 * t2) * lmax + (t3 - t2) * dx1 * mEnd;
    }
    return min(pq_eotf1(y), dstPeak);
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

// Continuous SMPTE ST 2094-40 / ATSC A/341 target-display adaptation:
// reaches exact dstPeak at nits == srcPeak (no peak dip or flat-top) and converges smoothly to identity as dstPeak -> srcPeak.
inline float tonemap_bezier_adapted(float nits, float srcPeak, float dstPeak, float targetDisplayNits,
                                    float4 knee, constant float4 *anchors) {
    if (targetDisplayNits <= 0.0) {
        return tonemap_bezier(nits, srcPeak, dstPeak, knee, anchors);
    }
    if (dstPeak >= srcPeak) {
        return min(nits, dstPeak);
    }
    float bezNorm = tonemap_bezier(nits, srcPeak, 1.0, knee, anchors);
    float refNorm = bt2390(nits, srcPeak, 0.0, dstPeak, 0.0) / max(dstPeak, 1e-6);
    if (dstPeak >= targetDisplayNits) {
        float pqSrc = pq_oetf1(srcPeak);
        float pqTgt = pq_oetf1(targetDisplayNits);
        float pqDst = pq_oetf1(dstPeak);
        float w = clamp((pqDst - pqTgt) / max(pqSrc - pqTgt, 1e-6), 0.0, 1.0);
        return min(dstPeak * mix(bezNorm, refNorm, w), dstPeak);
    }
    float pqTgt = pq_oetf1(targetDisplayNits);
    float pqDst = pq_oetf1(dstPeak);
    float pqFloor = pq_oetf1(100.0);
    float wDown = clamp((pqTgt - pqDst) / max(pqTgt - pqFloor, 1e-6), 0.0, 1.0);
    return min(dstPeak * mix(bezNorm, refNorm, wDown * 0.5), dstPeak);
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

inline float tonemap1_base(float nits, constant Uniforms &u) {
    float srcPeak = u.p0.y, srcMin = u.p0.z, dstPeak = u.p0.w, dstMin = u.p1.x;
    if (srcPeak <= dstPeak || kTonemap == 0) return min(nits, dstPeak);
    if (kTonemap == 1) return bt2390(nits, srcPeak, srcMin, dstPeak, dstMin);
    if (kTonemap == 4) return tonemap_spline(nits, srcPeak, srcMin, dstPeak, dstMin, u.p2.z);
    float x = nits / dstPeak, peak = srcPeak / dstPeak;
    if (kTonemap == 2) return dstPeak * hable_f(x * 2.0) / hable_f(peak * 2.0);
    return dstPeak * x * (1.0 + x / (peak * peak)) / (1.0 + x);   // extended Reinhard
}

// BT.2100 ICtCp: tone-map intensity only, scale chroma (BT.2390 §5.4) — avoids the hue/saturation shifts of maxRGB.
constant float3x3 LMS_FROM_2020 = float3x3(float3(0.4121093750, 0.1667480469, 0.0241699219), float3(0.5239257812, 0.7204589844, 0.0754394531), float3(0.0639648438, 0.1127929688, 0.9003906250));
constant float3x3 RGB2020_FROM_LMS = float3x3(float3(3.4366066943, -0.7913295556, -0.0259498997), float3(-2.5064521187, 1.9836004518, -0.0989137147), float3(0.0698454243, -0.1922708962, 1.1248636144));

inline float3 pq_oetf3(float3 nits) { return float3(pq_oetf1(nits.x), pq_oetf1(nits.y), pq_oetf1(nits.z)); }

inline float3 tonemap_base_rgb(float3 rgb, constant Uniforms &u, float3 srcLuma, bool srcIsBT2020) {
    if (u.p0.y <= u.p0.w || kTonemap == 0) return min(rgb, u.p0.w);
    if (!srcIsBT2020) {
        // Non-BT.2020 HDR (e.g. Display P3 PQ/HLG): map luminance using exact source primary weights.
        float y = max(dot(rgb, srcLuma), 0.0);
        if (y <= 1e-6) return float3(0.0);
        float y2 = tonemap1_base(y, u);
        return max(rgb * (y2 / y), 0.0);
    }
    float3 lmsP = pq_oetf3(max(LMS_FROM_2020 * rgb, 0.0));
    float I = 0.5 * (lmsP.x + lmsP.y);
    float ct = dot(lmsP, float3(6610.0, -13613.0, 7003.0)) / 4096.0;
    float cp = dot(lmsP, float3(17933.0, -17390.0, -543.0)) / 4096.0;
    float I2 = pq_oetf1(tonemap1_base(pq_eotf1(I), u));
    float sat = (I > 1e-6 && I2 > 1e-6 ? min(I / I2, I2 / I) : 1.0);
    ct *= sat; cp *= sat;
    float3 lmsP2 = float3(I2 + 0.008609037 * ct + 0.111029625 * cp,
                          I2 - 0.008609037 * ct - 0.111029625 * cp,
                          I2 + 0.560031336 * ct - 0.320627175 * cp);
    return max(RGB2020_FROM_LMS * pq_eotf(lmsP2), 0.0);
}

// Per SMPTE ST 2094-40 Annex B, HDR10+ Bezier tone mapping operates on linear maxRGB per window.
inline float3 apply_hdr10p_window(float3 rgb, float srcPeak, float dstPeak, float targetDisplayNits,
                                  float4 knee, constant float4 *anchors, float satWeight, float3 srcLuma) {
    float m = max(max(rgb.r, rgb.g), rgb.b);
    if (m <= 1e-6) return float3(0.0);
    float mapped = tonemap_bezier_adapted(m, srcPeak, dstPeak, targetDisplayNits, knee, anchors);
    float3 scaled = max(rgb * (mapped / m), 0.0);
    if (abs(satWeight - 1.0) > 1e-4) {
        float y = dot(scaled, srcLuma);
        scaled = max(float3(y) + (scaled - float3(y)) * clamp(satWeight, 0.0, 2.0), 0.0);
    }
    return scaled;
}

inline float3 tonemap(float3 rgb, constant Uniforms &u, constant DoviHDR10ExtUniforms &ext,
                      float2 uv, float3 srcLuma, bool srcIsBT2020) {
    // Apple CAEDRMetadata mode passes un-tonemapped legal linear signals straight to macOS WindowServer without pre-clipping.
    if (kTonemap == 5) return max(rgb, 0.0);
    bool hasHDR10Plus = (u.hdrKnee.w > 0.5) || (ext.hdr10pWin1Knee.x > 0.0) || (ext.hdr10pWin2Knee.x > 0.0);
    if (kTonemap == 0) return min(rgb, u.p0.w);
    if (!hasHDR10Plus) {
        return tonemap_base_rgb(rgb, u, srcLuma, srcIsBT2020);
    }
    float3 rgb0;
    if (u.hdrKnee.w > 0.5) {
        float p0 = ext.hdr10pWinPeaks.x > 0.0 ? ext.hdr10pWinPeaks.x : u.p0.y;
        float sat0 = ext.hdr10pMeta.w > 0.0 ? ext.hdr10pMeta.w : 1.0;
        rgb0 = apply_hdr10p_window(rgb, p0, u.p0.w, u.p2.w, u.hdrKnee, u.hdrAnchors, sat0, srcLuma);
    } else {
        rgb0 = tonemap_base_rgb(rgb, u, srcLuma, srcIsBT2020);
    }

    float frameAspect = ext.hdr10pWinPeaks.w > 1e-4 ? ext.hdr10pWinPeaks.w : 1.0;
    float w1 = (ext.hdr10pWin1Knee.x > 0.0) ? window_blend(uv, ext.hdr10pWin1Bounds, ext.hdr10pWin1Ellipse, ext.hdr10pWin1EllipseRot, frameAspect) : 0.0;
    float w2 = (ext.hdr10pWin2Knee.x > 0.0) ? window_blend(uv, ext.hdr10pWin2Bounds, ext.hdr10pWin2Ellipse, ext.hdr10pWin2EllipseRot, frameAspect) : 0.0;
    if (w1 <= 0.0 && w2 <= 0.0) return rgb0;

    float3 rgb1 = rgb0;
    if (w1 > 0.0) {
        float p1 = ext.hdr10pWinPeaks.y > 0.0 ? ext.hdr10pWinPeaks.y : u.p0.y;
        float s1 = ext.hdr10pWin1Knee.w > 0.0 ? ext.hdr10pWin1Knee.w : 1.0;
        rgb1 = apply_hdr10p_window(rgb, p1, u.p0.w, u.p2.w, ext.hdr10pWin1Knee, ext.hdr10pWin1Anchors, s1, srcLuma);
    }
    float3 rgb2 = rgb0;
    if (w2 > 0.0) {
        float p2 = ext.hdr10pWinPeaks.z > 0.0 ? ext.hdr10pWinPeaks.z : u.p0.y;
        float s2 = ext.hdr10pWin2Knee.w > 0.0 ? ext.hdr10pWin2Knee.w : 1.0;
        rgb2 = apply_hdr10p_window(rgb, p2, u.p0.w, u.p2.w, ext.hdr10pWin2Knee, ext.hdr10pWin2Anchors, s2, srcLuma);
    }

    // SMPTE ST 2094-40 §B.6.4: layer mode overwrites sequentially; weighted-average mode gives local
    // windows full weight at w == 1 (no 50% global contamination) and smoothly cross-fades across borders.
    bool layer1 = ext.hdr10pMeta.y > 0.5;
    bool layer2 = ext.hdr10pMeta.z > 0.5;
    if (layer1 || layer2) {
        float3 outRGB = rgb0;
        if (w1 > 0.0) outRGB = mix(outRGB, rgb1, w1);
        if (w2 > 0.0) outRGB = layer2 ? mix(outRGB, rgb2, w2) : ((w1 + w2 >= 1.0) ? ((rgb1 * w1 + rgb2 * w2) / (w1 + w2)) : (rgb0 * (1.0 - w1 - w2) + rgb1 * w1 + rgb2 * w2));
        return outRGB;
    }
    float wSum = w1 + w2;
    if (wSum >= 1.0) {
        return (rgb1 * w1 + rgb2 * w2) / wSum;
    }
    return rgb0 * (1.0 - wSum) + rgb1 * w1 + rgb2 * w2;
}

inline float pivoted_scurve(float v, float pivot) {
    float p = clamp(pivot, 0.05, 0.95);
    float u = (v < p) ? (0.5 * (v / p)) : (0.5 + 0.5 * ((v - p) / (1.0 - p)));
    float s = u * u * (3.0 - 2.0 * u);
    return (s < 0.5) ? (s * 2.0 * p) : (p + (s - 0.5) * 2.0 * (1.0 - p));
}

inline float3 apply_dovi_trim(float3 rgb, constant Uniforms &u, constant DoviHDR10ExtUniforms &ext, float dstPeak) {
    if (ext.trim0.x < 0.5) return rgb;
    // Operate in the normalized target-display PQ domain [0, 1] over [0, dstMaxPQ] so slope, offset,
    // power, and L1-pivoted S-curve share one consistent coordinate space matching the tone-mapped picture.
    float dstMaxPQ = max(pq_oetf1(max(dstPeak, 1.0)), 1e-4);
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
    // Map source L1 average through the active display EETF into target display PQ before locating the S-curve pivot.
    float pivot = 0.5;
    if (l1AvgPQ > l1MinPQ + 1e-3 && l1AvgPQ < l1MaxPQ) {
        float mappedAvgPQ = pq_oetf1(tonemap1_base(pq_eotf1(l1AvgPQ), u));
        pivot = clamp(mappedAvgPQ / dstMaxPQ, 0.15, 0.85);
    }
    // Fade black-level anchor & overall trim smoothly to exact identity as trim magnitude approaches neutral
    // so colored highlights converging to the neutral anchor share the exact downstream gamut_compress without stepping.
    float trimStrength = max(max(abs(ext.trim0.y), abs(ext.trim0.z)), max(abs(ext.trim0.w), abs(ext.trim1.w)));
    float totalTrimStrength = max(trimStrength, max(abs(ext.trim1.x), max(abs(ext.trim1.y), abs(ext.trim2.x))));
    float minNorm = min(l1MinPQ / dstMaxPQ, 0.25) * clamp(trimStrength * 10.0, 0.0, 1.0);
    float uNorm = clamp(I / dstMaxPQ, 0.0, 1.0);
    float u2 = pow(saturate(minNorm + max(uNorm - minNorm, 0.0) * gain + lift), gamma);
    if (abs(ext.trim1.w) > 1e-4) {
        float s = pivoted_scurve(u2, pivot);
        u2 = saturate(mix(u2, s, clamp(ext.trim1.w, -0.5, 0.5)));
    }
    float I2 = u2 * dstMaxPQ;
    float chromaScale = max(0.0, 1.0 + ext.trim1.x * 0.5) * max(0.0, 1.0 + ext.trim1.y * 0.5);
    // Guard chroma against negative RGB excursions when trim reduces intensity I2 < I.
    float intensityGuard = (I > 1e-5 && I2 < I) ? clamp(I2 / I, 0.0, 1.0) : 1.0;
    float effChromaScale = chromaScale * intensityGuard;
    ct *= effChromaScale; cp *= effChromaScale;
    float3 lmsP2 = float3(I2 + 0.008609037 * ct + 0.111029625 * cp,
                          I2 - 0.008609037 * ct - 0.111029625 * cp,
                          I2 + 0.560031336 * ct - 0.320627175 * cp);
    float3 outRGB = max(RGB2020_FROM_LMS * pq_eotf(lmsP2), 0.0);
    float msWeight = clamp(ext.trim1.z, -0.5, 1.0);
    if (abs(msWeight) > 1e-4) {
        float3 rgbPQ = pq_oetf3(max(rgb, 0.0));
        float maxC = max(max(rgbPQ.r, rgbPQ.g), rgbPQ.b);
        float uMax = clamp(maxC / dstMaxPQ, 0.0, 1.0);
        float uMax2 = pow(saturate(minNorm + max(uMax - minNorm, 0.0) * gain + lift), gamma);
        if (abs(ext.trim1.w) > 1e-4) {
            float s = pivoted_scurve(uMax2, pivot);
            uMax2 = saturate(mix(uMax2, s, clamp(ext.trim1.w, -0.5, 0.5)));
        }
        float maxC2 = uMax2 * dstMaxPQ;
        float ratio = maxC > 1e-5 ? pq_eotf1(maxC2) / max(pq_eotf1(maxC), 1e-5) : 1.0;
        float3 msRGB = max(rgb * ratio, 0.0);
        // Apply chromaScale consistently on the maxRGB branch so msWeight=1 does not swallow chroma trims.
        if (abs(effChromaScale - 1.0) > 1e-4) {
            float yMS = dot(msRGB, float3(0.2627, 0.6780, 0.0593));
            msRGB = max(float3(yMS) + (msRGB - float3(yMS)) * effChromaScale, 0.0);
        }
        outRGB = max(mix(outRGB, msRGB, msWeight), 0.0);
    }
    float blend = clamp(totalTrimStrength * 10.0, 0.0, 1.0);
    outRGB = mix(rgb, outRGB, blend);
    if (ext.trim2.x < -1e-4) {
        float clipCeiling = dstPeak * clamp(1.0 + ext.trim2.x * 0.5, 0.25, 1.0);
        outRGB = clamp(outRGB, 0.0, clipCeiling);
    }
    return max(outRGB, 0.0);
}

// Monotonic C^1 rational soft-shoulder for positive exposure boost: f(0)=0, f'(knee)=1, and f(ceiling*gain)==ceiling
// (never dips below ceiling as gain rises past 1.0, and converges continuously to identity as gain -> 1+).
inline float3 apply_exposure_soft_shoulder(float3 rgb, float ceiling, float gain) {
    if (abs(gain - 1.0) <= 1e-4) return rgb;
    float g = max(gain, 0.05);
    float3 boosted = max(rgb * g, 0.0);
    if (g <= 1.0) return boosted;
    float mx = max(max(boosted.r, boosted.g), boosted.b);
    float safeCeil = max(ceiling, 1e-3);
    float knee = mix(safeCeil, safeCeil * 0.85, saturate((g - 1.0) * 4.0));
    if (mx <= knee) return boosted;
    float head = max(safeCeil - knee, 1e-5);
    float maxOver = max((safeCeil * g - knee) / head, 1e-4);
    float over = min((mx - knee) / head, maxOver);
    float mapped = knee + head * (over * (1.0 + over / (maxOver * maxOver))) / (1.0 + over);
    return boosted * (mapped / mx);
}

// Black-anchored, C^1-continuous shadow lift for dark HDR scenes.
// For display-referred nits, operates in PQ over [0, sdrWhite]; for scene-referred Apple HLG (0..12),
// operates in perceptual square-root over [0, 3.1796] (75% HLG diffuse white).
// Maps p in [0, 1] via p2 = p + a*p*(1-p)^2 (a <= 0.85): f(0)=0, f(1)=1, f'(1)=1, and f'(p) >= 0.71 > 0.
inline float3 apply_hdr_shadow_lift(float3 rgb, float sdrWhite, float lift, float3 srcLuma, bool isSystemHLG) {
    if (lift <= 1e-4) return rgb;
    float y = dot(rgb, srcLuma);
    if (y <= 1e-7) return max(rgb, 0.0);
    float a = clamp(lift, 0.0, 1.0) * 0.85;
    if (isSystemHLG) {
        const float hlgDiffuseWhite = 3.1796;
        if (y >= hlgDiffuseWhite) return rgb;
        float p = sqrt(saturate(y / hlgDiffuseWhite));
        float om = 1.0 - p;
        float p2 = p + a * p * om * om;
        float y2 = p2 * p2 * hlgDiffuseWhite;
        return max(rgb * (y2 / y), 0.0);
    }
    float pqW = max(pq_oetf1(max(sdrWhite, 1.0)), 1e-4);
    float p = pq_oetf1(y) / pqW;
    if (p >= 1.0) return rgb;
    float om = 1.0 - p;
    float p2 = p + a * p * om * om;
    float y2 = pq_eotf1(p2 * pqW);
    return max(rgb * (y2 / y), 0.0);
}

// Target-gamut-aware perceptual gamut compression: uses exact output-primary CIE Y luminance weights
// to desaturate out-of-gamut negative channels toward true luminance and smoothly soft-limit highlights
// with C^0 continuity at mx == peak (zero discontinuity for in-gamut boundary colors).
inline float3 gamut_compress(float3 rgb, float peak, float3 outLuma) {
    float y = dot(rgb, outLuma);
    if (y <= 0.0) return max(rgb, 0.0);
    float mn = min(min(rgb.r, rgb.g), rgb.b);
    if (mn < 0.0) {
        rgb = y + (rgb - y) * (y / (y - mn));
    }
    float mx = max(max(rgb.r, rgb.g), rgb.b);
    if (mx > peak) {
        // Hue-preserving peak scaling with C^0-continuous highlight desaturation proportional to overshoot
        float3 scaled = rgb * (peak / mx);
        float ys = dot(scaled, outLuma);
        float overshoot = saturate((mx - peak) / max(mx, 1e-6));
        float desatAmt = 0.35 * overshoot;
        rgb = mix(scaled, float3(ys), desatAmt);
    }
    return clamp(rgb, 0.0, peak);
}

// ---------- Dolby Vision (single-layer P5 / P7 FEL / P8.x) RPU reconstruction ----------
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

inline float3 dovi_to_nits(float3 ycc, float2 uv, float4 chromaXform, constant DoviParams &d, constant DoviHDR10ExtUniforms &ext,
                             texture2d<float> el0, texture2d<float> el1, sampler s) {
    float3 r = float3(dovi_reshape(ycc.x, ycc, d.comp[0]), dovi_reshape(ycc.y, ycc, d.comp[1]), dovi_reshape(ycc.z, ycc, d.comp[2]));
    if (ext.elParams.x > 0.5) {
        float2 elChromaUV = clamp(uv * chromaXform.zw + chromaXform.xy, float2(0.0), float2(1.0));
        float3 el = float3(el0.sample(s, uv).r, el1.sample(s, elChromaUV).rg) * ext.elParams.y;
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

// ---------- sampling (with exact AVChromaLocation chroma siting for both even & odd dimensions) ----------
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
inline float3 sampleYUV(float2 uv, float4 chromaXform, texture2d<float> t0, texture2d<float> t1, texture2d<float> t2, sampler s, bool highQuality) {
    float y = resample(t0, uv, s, highQuality).r;
    float2 cuv = clamp(uv * chromaXform.zw + chromaXform.xy, float2(0.0), float2(1.0));
    float2 c = kPlanar ? float2(resample(t1, cuv, s, highQuality).r, resample(t2, cuv, s, highQuality).r) : resample(t1, cuv, s, highQuality).rg;
    return float3(y, c);
}

// True zero-mean triangular-PDF (TPDF) dithering in [-1, +1] LSB using two uncorrelated hash channels.
inline float tpdf_dither(float2 pos) {
    float2 p1 = fract(pos * float2(0.1031, 0.1030));
    p1 += dot(p1, p1.yx + 33.33);
    float u1 = fract((p1.x + p1.y) * p1.x);
    float2 p2 = fract((pos + float2(53.7, 97.1)) * float2(0.1031, 0.11369));
    p2 += dot(p2, p2.yx + 19.19);
    float u2 = fract((p2.x + p2.y) * p2.y);
    return u1 - u2;
}

inline float3 apply_eq(float3 rgb, float4 eq0, float4 eq1, float3 lumaW) {
    if (eq1.z < 0.5) return rgb;
    float3 c = (rgb - 0.5) * eq0.y + 0.5 + eq0.x;
    c = pow(max(c, 0.0), 1.0 / max(eq0.w, 0.05));
    float y = dot(c, lumaW);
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
    float3 srcLuma = u.srcLuma.xyz;
    float3 outLuma = u.outLuma.xyz;
    int decodeFlags = int(u.srcLuma.w + 0.5);
    bool isBT2020CL = (decodeFlags & 1) != 0;
    bool srcIsBT2020 = (decodeFlags & 2) != 0;
    int srcTransfer = int(u.outLuma.w + 0.5);
    float3 x = sampleYUV(in.uv, u.chroma, t0, t1, t2, s, u.p2.y > 0.5) * u.p0.x;
    float3 rgbp = (u.yuv * float4(x, 1.0)).rgb;          // non-linear R'G'B' (or normalized Yc',Cbc',Crc' for CL)
    if (isBT2020CL) {
        rgbp = bt2020_cl_to_rgbp(rgbp);
    }
    if (kMode == 0) {
        float3 out0 = saturate(rgbp);
        if (u.eq1.w > 0.5 || srcTransfer != 0) {
            // Decode source EOTF (linear, SMPTE 428 / DCI 2.6, or sRGB), apply Bradford/gamut matrix if needed, encode to sRGB.
            float3 lin0;
            if (srcTransfer == 1) lin0 = out0;
            else if (srcTransfer == 2) lin0 = pow(out0, 2.6);
            else lin0 = srgb_to_linear(out0);
            if (u.eq1.w > 0.5) {
                lin0 = (u.gamut * float4(lin0, 0.0)).rgb;
                lin0 = gamut_compress(lin0, 1.0, outLuma);
            }
            out0 = saturate(linear_to_srgb(lin0));
        }
        if (u.eq1.z > 0.5) out0 = saturate(apply_eq(out0, u.eq0, u.eq1, outLuma));
        if (u.p2.x > 0.0) out0 = saturate(out0 + tpdf_dither(in.pos.xy) * u.p2.x);
        return float4(out0, 1.0);
    }

    bool isSystemHLG = (kTonemap == 5) && (u.hdrOpt.z > 0.5);
    float3 nits;
    if (kMode == 4) nits = dovi_to_nits(x, in.uv, u.chroma, dovi, ext, el0, el1, s);
    else if (kMode == 1) nits = pq_eotf(saturate(rgbp));
    else if (kMode == 2) nits = isSystemHLG ? (hlg_inv_oetf(saturate(rgbp)) * 12.0) : hlg_ootf(hlg_inv_oetf(saturate(rgbp)), u.p1.z, srcLuma);
    else if (srcTransfer == 1) nits = saturate(rgbp) * u.p1.y;
    else if (srcTransfer == 2) nits = pow(saturate(rgbp), 2.6) * u.p1.y;
    else nits = pow(saturate(rgbp), 2.4) * u.p1.y;       // SDR (BT.1886) -> nits at sdrWhite

    if (kMode != 3) nits = tonemap(nits, u, ext, in.uv, srcLuma, srcIsBT2020);
    if (kMode == 4) nits = apply_dovi_trim(nits, u, ext, u.p0.w);
    if (kMode != 3 && u.hdrOpt.x > 1e-4) {
        nits = apply_hdr_shadow_lift(nits, u.p1.y, u.hdrOpt.x, srcLuma, isSystemHLG);
    }
    float3 lin = (u.gamut * float4(nits, 0.0)).rgb;      // -> output primaries (709 / P3 / 2020)
    if (kTonemap == 5) {
        // Apple CAEDRMetadata path: repair negative out-of-gamut channels without pre-clipping legal HDR highlights to masteringMax.
        float y = dot(lin, outLuma);
        float mn = min(min(lin.r, lin.g), lin.b);
        if (y <= 0.0) lin = max(lin, 0.0);
        else if (mn < 0.0) lin = y + (lin - y) * (y / (y - mn));
        lin = clamp(lin, 0.0, u.p0.w);
    } else {
        lin = gamut_compress(lin, u.p0.w, outLuma);
    }
    float3 out = lin / u.p1.w;                           // extended linear: 1.0 = outScale (or 0..12 scene-linear for Apple HLG)
    float maxOut = max(u.p0.w / max(u.p1.w, 1e-4), 1.0);
    // Merge Apple EDR manual exposure (u.hdrOpt.y) and HDR EQ brightness (u.eq0.x) into ONE soft-shoulder pass.
    float combinedExposure = (kMode != 3) ? (u.hdrOpt.y * ((u.eq1.z > 0.5) ? exp2(u.eq0.x * 2.0) : 1.0)) : 1.0;
    if (kMode != 3 && abs(combinedExposure - 1.0) > 1e-4) {
        out = apply_exposure_soft_shoulder(out, maxOut, combinedExposure);
    }
    if (u.eq1.z > 0.5) {
        if (kMode == 3) {
            float3 norm = pow(saturate(out / maxOut), 1.0 / 2.2);
            norm = saturate(apply_eq(norm, u.eq0, u.eq1, outLuma));
            out = pow(norm, 2.2) * maxOut;
        } else {
            // Black-anchored, mastering-peak-independent HDR contrast & gamma pivoted on fixed diffuse white / mid-gray.
            float whiteRef = isSystemHLG ? 3.1796 : 1.0;
            float contrastPivot = whiteRef * 0.25;
            float y = dot(out, outLuma);
            if (y > 1e-7) {
                float y2 = y;
                if (abs(u.eq0.y - 1.0) > 1e-4) {
                    y2 = contrastPivot * pow(max(y2 / contrastPivot, 0.0), u.eq0.y);
                }
                if (abs(u.eq0.w - 1.0) > 1e-4) {
                    y2 = whiteRef * pow(max(y2 / whiteRef, 0.0), 1.0 / max(u.eq0.w, 0.05));
                }
                out *= (y2 / y);
            }
            if (abs(u.eq0.z - 1.0) > 1e-4 || abs(u.eq1.y) > 1e-4 || u.eq1.x < 0.9999) {
                float yC = dot(out, outLuma);
                float3 chroma = out - yC;
                float3 k = float3(0.57735027);
                float3 rot = chroma * u.eq1.x + cross(k, chroma) * u.eq1.y + k * dot(k, chroma) * (1.0 - u.eq1.x);
                out = float3(yC) + rot * u.eq0.z;
            }
            out = gamut_compress(out, maxOut, outLuma);
        }
    }
    if (u.p2.x > 0.0) {
        // Output target is 8-bit sRGB (.bgra8Unorm_srgb): scale TPDF dither by sRGB slope in linear domain.
        float3 dLdS = max(float3(1.0 / 12.92), 2.4 * pow(saturate(out), float3(1.4 / 2.4)) / 1.055);
        out = max(out + tpdf_dither(in.pos.xy) * u.p2.x * dLdS, 0.0);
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
struct SubUniforms { float4x4 gamut; float4 p; };          // p.x = linear output (0/1), p.y = gain (output units), p.z = sdrGamutConvert (0/1)
struct SubVSOut { float4 pos [[position]]; float2 uv; float4 color; };

vertex SubVSOut subVertex(uint vid [[vertex_id]], uint iid [[instance_id]], const device SubQuad *quads [[buffer(0)]]) {
    SubQuad q = quads[iid];
    float2 p = float2((vid & 1) ? q.rect.z : q.rect.x, (vid & 2) ? q.rect.w : q.rect.y);
    float2 t = float2((vid & 1) ? q.uv.z : q.uv.x, (vid & 2) ? q.uv.y : q.uv.w);
    SubVSOut o; o.pos = float4(p, 0, 1); o.uv = t; o.color = q.color; return o;
}

inline float3 subColor(float3 c, constant SubUniforms &u) {
    if (u.p.x >= 0.5) {
        float3 lin = srgb_to_linear(c);
        return max((u.gamut * float4(lin, 0.0)).rgb, 0.0) * u.p.y;
    }
    if (u.p.z >= 0.5) {
        float3 lin = srgb_to_linear(c);
        float3 mapped = max((u.gamut * float4(lin, 0.0)).rgb, 0.0);
        return saturate(linear_to_srgb(mapped));
    }
    return c;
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
