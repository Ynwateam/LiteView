#import "Screen.h"
#import "Cadence.h"
#import "VideoSR.h"
#import "L10n.h"
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <math.h>

static const int kOutW = 1920;
static const int kOutH = 1080;
static const int kQhdW = 2560;
static const int kQhdH = 1440;

typedef struct {
    uint32_t fullRange;
    uint32_t bt601;
    uint32_t oledColors;
    uint32_t hasHistory;
    float framePhase;
    uint32_t strongAA;
} LVColorParams;

typedef struct {
    uint32_t rect[4];
    float ditherAmp;
    float framePhase;
} LVPresentParams;

static NSString *const kLVMetalSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct LVColorParams {\n"
"    uint fullRange;\n"
"    uint bt601;\n"
"    uint oledColors;\n"
"    uint hasHistory;\n"
"    float framePhase;\n"
"    uint strongAA;\n"
"};\n"
"\n"
"struct LVPresentParams {\n"
"    uint rect[4];\n"
"    float ditherAmp;\n"
"    float framePhase;\n"
"};\n"
"\n"
"inline float3 yuv_to_rgb(float yRaw, float2 uvRaw, constant LVColorParams &p) {\n"
"    float y, cb, cr;\n"
"    if (p.fullRange) {\n"
"        y = yRaw;\n"
"        cb = uvRaw.x - (128.0f / 255.0f);\n"
"        cr = uvRaw.y - (128.0f / 255.0f);\n"
"    } else {\n"
"        y = (yRaw - (16.0f / 255.0f)) * (255.0f / 219.0f);\n"
"        cb = (uvRaw.x - (128.0f / 255.0f)) * (255.0f / 224.0f);\n"
"        cr = (uvRaw.y - (128.0f / 255.0f)) * (255.0f / 224.0f);\n"
"    }\n"
"    float3 rgb;\n"
"    if (p.bt601) {\n"
"        rgb.r = y + 1.402f * cr;\n"
"        rgb.g = y - 0.344136f * cb - 0.714136f * cr;\n"
"        rgb.b = y + 1.772f * cb;\n"
"    } else {\n"
"        rgb.r = y + 1.5748f * cr;\n"
"        rgb.g = y - 0.187324f * cb - 0.468124f * cr;\n"
"        rgb.b = y + 1.8556f * cb;\n"
"    }\n"
"    return clamp(rgb, 0.0f, 1.0f);\n"
"}\n"
"\n"
"inline float3 rgb_to_ycocg(float3 c) {\n"
"    float y  =  0.25f * c.r + 0.5f * c.g + 0.25f * c.b;\n"
"    float co =  0.50f * c.r              - 0.50f * c.b;\n"
"    float cg = -0.25f * c.r + 0.5f * c.g - 0.25f * c.b;\n"
"    return float3(y, co, cg);\n"
"}\n"
"\n"
"inline float3 ycocg_to_rgb(float3 ycc) {\n"
"    float tmp = ycc.x - ycc.z;\n"
"    float r = tmp + ycc.y;\n"
"    float g = ycc.x + ycc.z;\n"
"    float b = tmp - ycc.y;\n"
"    return clamp(float3(r, g, b), 0.0f, 1.0f);\n"
"}\n"
"\n"
"inline float3 apply_oled_grade(float3 rgb) {\n"
"    // Perceptual micro-contrast toe/shoulder preserving black=0, white=1.\n"
"    float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));\n"
"    float targetLuma = clamp(luma + 0.14f * luma * (1.0f - luma) * (2.0f * luma - 1.0f), 0.0f, 1.0f);\n"
"    float lumaScale = (luma > 1e-4f) ? (targetLuma / luma) : 1.0f;\n"
"    float3 contrasted = clamp(rgb * mix(1.0f, lumaScale, 0.85f), 0.0f, 1.0f);\n"
"    // Smart vibrance: boosts muted mid-tones more than already saturated colors.\n"
"    float mx = max(contrasted.r, max(contrasted.g, contrasted.b));\n"
"    float mn = min(contrasted.r, min(contrasted.g, contrasted.b));\n"
"    float sat = mx - mn;\n"
"    float vib = 0.26f * (1.0f - sat * 0.75f);\n"
"    float gray = dot(contrasted, float3(0.2126f, 0.7152f, 0.0722f));\n"
"    return clamp(mix(float3(gray), contrasted, 1.0f + vib), 0.0f, 1.0f);\n"
"}\n"
"\n"
"inline float ign_noise(uint2 pos, float phase) {\n"
"    float2 p = float2(pos) + phase * float2(5.588238f, 11.176476f);\n"
"    return fract(52.9829189f * fract(dot(p, float2(0.06711056f, 0.00583715f))));\n"
"}\n"
"\n"
"inline float2 pixel_art_uv(uint2 gid, float2 srcSize, float2 dstSize) {\n"
"    float2 fw = srcSize / dstSize;\n"
"    float2 p = (float2(gid) + 0.5f) * fw;\n"
"    float2 i = floor(p);\n"
"    float2 f = p - i;\n"
"    float2 adj = float2(0.0f);\n"
"    if (fw.x <= 1.0f) {\n"
"        adj.x = clamp(f.x / fw.x - 0.5f, -0.5f, 0.0f) + clamp((f.x - 1.0f) / fw.x + 0.5f, 0.0f, 0.5f);\n"
"    } else {\n"
"        adj.x = f.x - 0.5f;\n"
"    }\n"
"    if (fw.y <= 1.0f) {\n"
"        adj.y = clamp(f.y / fw.y - 0.5f, -0.5f, 0.0f) + clamp((f.y - 1.0f) / fw.y + 0.5f, 0.0f, 0.5f);\n"
"    } else {\n"
"        adj.y = f.y - 0.5f;\n"
"    }\n"
"    return (i + 0.5f + adj) / srcSize;\n"
"}\n"
"\n"
"inline float smaa_ramp_area(float d, float m) {\n"
"    if (m <= 0.0f) return 0.0f;\n"
"    float dx = clamp(m - d, 0.0f, 1.0f);\n"
"    if (dx <= 0.0f) return 0.0f;\n"
"    float t0 = clamp(1.0f - d / m, 0.0f, 1.0f);\n"
"    float t1 = clamp(1.0f - (d + dx) / m, 0.0f, 1.0f);\n"
"    return 0.25f * (t0 + t1) * dx;\n"
"}\n"
"\n"
"inline float smaa_luma(float3 c) {\n"
"    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));\n"
"}\n"
"\n"
"kernel void smaa_edges(texture2d<float, access::read> inTex [[texture(0)]],\n"
"                       texture2d<float, access::write> outEdges [[texture(1)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = inTex.get_width(), h = inTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(w, h);\n"
"    int2 p = int2(gid);\n"
"    float3 c  = inTex.read(uint2(p)).rgb;\n"
"    float3 cL = inTex.read(uint2(clamp(p + int2(-1,  0), int2(0), dims - 1))).rgb;\n"
"    float3 cT = inTex.read(uint2(clamp(p + int2( 0, -1), int2(0), dims - 1))).rgb;\n"
"    float3 cR = inTex.read(uint2(clamp(p + int2( 1,  0), int2(0), dims - 1))).rgb;\n"
"    float3 cB = inTex.read(uint2(clamp(p + int2( 0,  1), int2(0), dims - 1))).rgb;\n"
"    float3 cLL = inTex.read(uint2(clamp(p + int2(-2,  0), int2(0), dims - 1))).rgb;\n"
"    float3 cTT = inTex.read(uint2(clamp(p + int2( 0, -2), int2(0), dims - 1))).rgb;\n"
"\n"
"    float dL = max(abs(smaa_luma(c) - smaa_luma(cL)), max(abs(c.r - cL.r), max(abs(c.g - cL.g), abs(c.b - cL.b))) * 0.75f);\n"
"    float dT = max(abs(smaa_luma(c) - smaa_luma(cT)), max(abs(c.r - cT.r), max(abs(c.g - cT.g), abs(c.b - cT.b))) * 0.75f);\n"
"    float2 edges = step(float2(0.052f), float2(dL, dT));\n"
"    if (edges.x + edges.y > 0.0f) {\n"
"        float dR = abs(smaa_luma(c) - smaa_luma(cR));\n"
"        float dB = abs(smaa_luma(c) - smaa_luma(cB));\n"
"        float dLL = abs(smaa_luma(cL) - smaa_luma(cLL));\n"
"        float dTT = abs(smaa_luma(cT) - smaa_luma(cTT));\n"
"        float maxC = max(max(dL, dT), max(max(dR, dB), max(dLL, dTT)));\n"
"        edges *= step(0.45f * maxC, float2(dL, dT));\n"
"    }\n"
"    outEdges.write(float4(edges, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void smaa_weights(texture2d<float, access::read> inEdges [[texture(0)]],\n"
"                         texture2d<float, access::write> outWeights [[texture(1)]],\n"
"                         uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = inEdges.get_width(), h = inEdges.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int iw = int(w), ih = int(h);\n"
"    int px = int(gid.x), py = int(gid.y);\n"
"    float2 e = inEdges.read(gid).rg;\n"
"    float4 weights = float4(0.0f);\n"
"\n"
"    if (e.g > 0.5f) {\n"
"        int dL = 0, dR = 0;\n"
"        while (dL < 24 && (px - dL - 1) >= 0 && inEdges.read(uint2(px - dL - 1, py)).g > 0.5f) dL++;\n"
"        while (dR < 24 && (px + dR + 1) < iw  && inEdges.read(uint2(px + dR + 1, py)).g > 0.5f) dR++;\n"
"        int xL = px - dL;\n"
"        int xR = px + dR + 1;\n"
"        bool upL   = (py > 0) && (inEdges.read(uint2(xL, py - 1)).r > 0.5f);\n"
"        bool downL = (inEdges.read(uint2(xL, py)).r > 0.5f);\n"
"        bool upR   = (xR < iw && py > 0) && (inEdges.read(uint2(xR, py - 1)).r > 0.5f);\n"
"        bool downR = (xR < iw) && (inEdges.read(uint2(xR, py)).r > 0.5f);\n"
"        int L = dL + dR + 1;\n"
"        if (L >= 2) {\n"
"            float m = 0.5f * float(L);\n"
"            float aL = smaa_ramp_area(float(dL), m);\n"
"            float aR = smaa_ramp_area(float(dR), m);\n"
"            bool crossL = (upL != downL);\n"
"            bool crossR = (upR != downR);\n"
"            if (crossL && crossR && ((upL && upR) || (downL && downR))) {\n"
"                aL *= 0.5f; aR *= 0.5f;\n"
"            }\n"
"            if (crossL) { if (downL) weights.x += aL; else weights.y += aL; }\n"
"            if (crossR) { if (downR) weights.x += aR; else weights.y += aR; }\n"
"        }\n"
"    }\n"
"\n"
"    if (e.r > 0.5f) {\n"
"        int dT = 0, dB = 0;\n"
"        while (dT < 24 && (py - dT - 1) >= 0 && inEdges.read(uint2(px, py - dT - 1)).r > 0.5f) dT++;\n"
"        while (dB < 24 && (py + dB + 1) < ih  && inEdges.read(uint2(px, py + dB + 1)).r > 0.5f) dB++;\n"
"        int yT = py - dT;\n"
"        int yB = py + dB + 1;\n"
"        bool leftT  = (px > 0) && (inEdges.read(uint2(px - 1, yT)).g > 0.5f);\n"
"        bool rightT = (inEdges.read(uint2(px, yT)).g > 0.5f);\n"
"        bool leftB  = (yB < ih && px > 0) && (inEdges.read(uint2(px - 1, yB)).g > 0.5f);\n"
"        bool rightB = (yB < ih) && (inEdges.read(uint2(px, yB)).g > 0.5f);\n"
"        int L = dT + dB + 1;\n"
"        if (L >= 2) {\n"
"            float m = 0.5f * float(L);\n"
"            float aT = smaa_ramp_area(float(dT), m);\n"
"            float aB = smaa_ramp_area(float(dB), m);\n"
"            bool crossT = (leftT != rightT);\n"
"            bool crossB = (leftB != rightB);\n"
"            if (crossT && crossB && ((leftT && leftB) || (rightT && rightB))) {\n"
"                aT *= 0.5f; aB *= 0.5f;\n"
"            }\n"
"            if (crossT) { if (rightT) weights.z += aT; else weights.w += aT; }\n"
"            if (crossB) { if (rightB) weights.z += aB; else weights.w += aB; }\n"
"        }\n"
"    }\n"
"\n"
"    // Diagonal L-corner anti-aliasing (45-degree stair-steps).\n"
"    if (e.r > 0.5f && e.g > 0.5f) {\n"
"        bool diagNE = (px + 1 < iw && py > 0) && (inEdges.read(uint2(px + 1, py - 1)).r > 0.5f || inEdges.read(uint2(px + 1, py - 1)).g > 0.5f);\n"
"        bool diagSW = (px > 0 && py + 1 < ih) && (inEdges.read(uint2(px - 1, py + 1)).r > 0.5f || inEdges.read(uint2(px - 1, py + 1)).g > 0.5f);\n"
"        bool diagNW = (px > 0 && py > 0) && (inEdges.read(uint2(px - 1, py - 1)).r > 0.5f || inEdges.read(uint2(px - 1, py - 1)).g > 0.5f);\n"
"        bool diagSE = (px + 1 < iw && py + 1 < ih) && (inEdges.read(uint2(px + 1, py + 1)).r > 0.5f || inEdges.read(uint2(px + 1, py + 1)).g > 0.5f);\n"
"        if (diagNE || diagSW) { weights.x += 0.22f; weights.z += 0.22f; }\n"
"        if (diagNW || diagSE) { weights.y += 0.22f; weights.w += 0.22f; }\n"
"    }\n"
"    outWeights.write(min(weights, float4(0.68f)), gid);\n"
"}\n"
"\n"
"kernel void smaa_blend(texture2d<float, access::read> inTex [[texture(0)]],\n"
"                       texture2d<float, access::read> inWeights [[texture(1)]],\n"
"                       texture2d<float, access::write> outTex [[texture(2)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = inTex.get_width(), h = inTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(w, h);\n"
"    int2 p = int2(gid);\n"
"    float3 c = inTex.read(gid).rgb;\n"
"    float wt = inWeights.read(gid).x;\n"
"    float wb = (p.y + 1 < dims.y) ? inWeights.read(uint2(p.x, p.y + 1)).y : 0.0f;\n"
"    float wl = inWeights.read(gid).z;\n"
"    float wr = (p.x + 1 < dims.x) ? inWeights.read(uint2(p.x + 1, p.y)).w : 0.0f;\n"
"    float vSum = wt + wb;\n"
"    float hSum = wl + wr;\n"
"    if (vSum < 1e-4f && hSum < 1e-4f) {\n"
"        outTex.write(float4(c, 1.0f), gid);\n"
"        return;\n"
"    }\n"
"    float3 res = c;\n"
"    if (vSum >= hSum) {\n"
"        float3 up   = inTex.read(uint2(clamp(p + int2(0, -1), int2(0), dims - 1))).rgb;\n"
"        float3 down = inTex.read(uint2(clamp(p + int2(0,  1), int2(0), dims - 1))).rgb;\n"
"        float scale = (vSum > 0.5f) ? (0.5f / vSum) : 1.0f;\n"
"        float tw = wt * scale, bw = wb * scale;\n"
"        res = c * (1.0f - tw - bw) + up * tw + down * bw;\n"
"    } else {\n"
"        float3 left  = inTex.read(uint2(clamp(p + int2(-1, 0), int2(0), dims - 1))).rgb;\n"
"        float3 right = inTex.read(uint2(clamp(p + int2( 1, 0), int2(0), dims - 1))).rgb;\n"
"        float scale = (hSum > 0.5f) ? (0.5f / hSum) : 1.0f;\n"
"        float lw = wl * scale, rw = wr * scale;\n"
"        res = c * (1.0f - lw - rw) + left * lw + right * rw;\n"
"    }\n"
"    outTex.write(float4(clamp(res, 0.0f, 1.0f), 1.0f), gid);\n"
"}\n"
"\n"
"inline float3 sample_nv12_guided(texture2d<float, access::read> texY,\n"
"                                 texture2d<float, access::read> texUV,\n"
"                                 int2 pos, int2 ySize, int2 uvSize,\n"
"                                 constant LVColorParams &p) {\n"
"    int2 cpos = clamp(pos, int2(0), ySize - 1);\n"
"    float yc = texY.read(uint2(cpos)).r;\n"
"    float2 uvCoord = (float2(cpos) + 0.5f) * 0.5f - 0.5f;\n"
"    int2 uv0 = int2(floor(uvCoord));\n"
"    float2 f = uvCoord - float2(uv0);\n"
"    float2 uvSum = float2(0.0f);\n"
"    float wSum = 0.0f;\n"
"    for (int dy = 0; dy <= 1; dy++) {\n"
"        float wy = dy ? f.y : (1.0f - f.y);\n"
"        int uy = clamp(uv0.y + dy, 0, uvSize.y - 1);\n"
"        int ly = clamp(uy * 2, 0, ySize.y - 1);\n"
"        for (int dx = 0; dx <= 1; dx++) {\n"
"            float wx = dx ? f.x : (1.0f - f.x);\n"
"            int ux = clamp(uv0.x + dx, 0, uvSize.x - 1);\n"
"            int lx = clamp(ux * 2, 0, ySize.x - 1);\n"
"            float yn = texY.read(uint2(lx, ly)).r;\n"
"            float wl = exp(-abs(yc - yn) * 14.0f);\n"
"            float w = wx * wy * wl + 1e-4f;\n"
"            uvSum += texUV.read(uint2(ux, uy)).rg * w;\n"
"            wSum += w;\n"
"        }\n"
"    }\n"
"    return yuv_to_rgb(yc, uvSum / wSum, p);\n"
"}\n"
"\n"
"kernel void nv12_to_rgba(texture2d<float, access::sample> texY [[texture(0)]],\n"
"                         texture2d<float, access::sample> texUV [[texture(1)]],\n"
"                         texture2d<float, access::write> outTex [[texture(2)]],\n"
"                         constant LVColorParams &p [[buffer(0)]],\n"
"                         constant uint &filterMode [[buffer(1)]],\n"
"                         uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outTex.get_width(), h = outTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 srcSize = float2(texY.get_width(), texY.get_height());\n"
"    float2 dstSize = float2(w, h);\n"
"    float2 uv = (filterMode == 1) ? pixel_art_uv(gid, srcSize, dstSize) : ((float2(gid) + 0.5f) / dstSize);\n"
"    float y = texY.sample(lin, uv).r;\n"
"    float2 c = texUV.sample(lin, uv).rg;\n"
"    float3 rgb = yuv_to_rgb(y, c, p);\n"
"    if (p.oledColors) rgb = apply_oled_grade(rgb);\n"
"    outTex.write(float4(rgb, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void nv12_guided_to_rgba(texture2d<float, access::read> texY [[texture(0)]],\n"
"                                texture2d<float, access::read> texUV [[texture(1)]],\n"
"                                texture2d<float, access::write> outTex [[texture(2)]],\n"
"                                constant LVColorParams &p [[buffer(0)]],\n"
"                                uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outTex.get_width(), h = outTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 ySize = int2(texY.get_width(), texY.get_height());\n"
"    int2 uvSize = int2(texUV.get_width(), texUV.get_height());\n"
"    float3 rgb = sample_nv12_guided(texY, texUV, int2(gid), ySize, uvSize, p);\n"
"    outTex.write(float4(rgb, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void rgba_to_rgba(texture2d<float, access::sample> inTex [[texture(0)]],\n"
"                         texture2d<float, access::write> outTex [[texture(1)]],\n"
"                         constant LVColorParams &p [[buffer(0)]],\n"
"                         constant uint &filterMode [[buffer(1)]],\n"
"                         uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outTex.get_width(), h = outTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 srcSize = float2(inTex.get_width(), inTex.get_height());\n"
"    float2 dstSize = float2(w, h);\n"
"    float3 rgb;\n"
"    if (filterMode == 2 && inTex.get_width() == w && inTex.get_height() == h) {\n"
"        rgb = clamp(inTex.read(gid).rgb, 0.0f, 1.0f);\n"
"    } else {\n"
"        float2 uv = (filterMode == 1) ? pixel_art_uv(gid, srcSize, dstSize) : ((float2(gid) + 0.5f) / dstSize);\n"
"        rgb = clamp(inTex.sample(lin, uv).rgb, 0.0f, 1.0f);\n"
"    }\n"
"    rgb = clamp(rgb, 0.0f, 1.0f);\n"
"    if (p.oledColors) rgb = apply_oled_grade(rgb);\n"
"    outTex.write(float4(rgb, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void rgba_to_nv12(texture2d<float, access::sample> inTex [[texture(0)]],\n"
"                         texture2d<float, access::write> outY [[texture(1)]],\n"
"                         texture2d<float, access::write> outUV [[texture(2)]],\n"
"                         uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outY.get_width(), h = outY.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 uv = (float2(gid) + 0.5f) / float2(w, h);\n"
"    float3 c = clamp(inTex.sample(lin, uv).rgb, 0.0f, 1.0f);\n"
"    float y = 0.2126f * c.r + 0.7152f * c.g + 0.0722f * c.b;\n"
"    outY.write(float4(y * (219.0f / 255.0f) + (16.0f / 255.0f), 0, 0, 1), gid);\n"
"    if ((gid.x & 1u) == 0u && (gid.y & 1u) == 0u) {\n"
"        float2 uvp = (float2(gid) + 1.0f) / float2(w, h);\n"
"        float3 ca = clamp(inTex.sample(lin, uvp).rgb, 0.0f, 1.0f);\n"
"        float ya = 0.2126f * ca.r + 0.7152f * ca.g + 0.0722f * ca.b;\n"
"        float cb = (ca.b - ya) / 1.8556f * (224.0f / 255.0f) + (128.0f / 255.0f);\n"
"        float cr = (ca.r - ya) / 1.5748f * (224.0f / 255.0f) + (128.0f / 255.0f);\n"
"        outUV.write(float4(clamp(cb, 0.0f, 1.0f), clamp(cr, 0.0f, 1.0f), 0, 1), gid >> 1);\n"
"    }\n"
"}\n"
"\n"
"kernel void preclean_nv12_y(texture2d<float, access::read> inY [[texture(0)]],\n"
"                            texture2d<float, access::write> outY [[texture(1)]],\n"
"                            uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = inY.get_width(), h = inY.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    float yc = inY.read(gid).r;\n"
"    bool onBlock = ((gid.x & 7u) == 0u || (gid.x & 7u) == 7u || (gid.y & 7u) == 0u || (gid.y & 7u) == 7u);\n"
"    float sigma = onBlock ? 0.025f : 0.014f;\n"
"    float inv2s2 = -0.5f / (sigma * sigma);\n"
"    float sum = 0.0f, wSum = 0.0f;\n"
"    float maxDiff = 0.0f;\n"
"    int2 dims = int2(w, h);\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            int2 np = clamp(int2(gid) + int2(dx, dy), int2(0), dims - 1);\n"
"            float yn = inY.read(uint2(np)).r;\n"
"            float d = yn - yc;\n"
"            maxDiff = max(maxDiff, abs(d));\n"
"            float ws = (dx == 0 && dy == 0) ? 1.0f : ((dx == 0 || dy == 0) ? 0.65f : 0.40f);\n"
"            float wt = ws * exp(d * d * inv2s2);\n"
"            sum += yn * wt;\n"
"            wSum += wt;\n"
"        }\n"
"    }\n"
"    float filtered = sum / wSum;\n"
"    // Extra gentle 2-tap deband in ultra-flat sky/wall gradients.\n"
"    if (maxDiff < 0.022f) {\n"
"        float y2 = 0.25f * (\n"
"            inY.read(uint2(clamp(int2(gid) + int2(-2, 0), int2(0), dims - 1))).r +\n"
"            inY.read(uint2(clamp(int2(gid) + int2( 2, 0), int2(0), dims - 1))).r +\n"
"            inY.read(uint2(clamp(int2(gid) + int2( 0,-2), int2(0), dims - 1))).r +\n"
"            inY.read(uint2(clamp(int2(gid) + int2( 0, 2), int2(0), dims - 1))).r);\n"
"        if (abs(y2 - filtered) < 0.018f) filtered = mix(filtered, y2, 0.35f);\n"
"    }\n"
"    outY.write(float4(filtered, 0, 0, 1), gid);\n"
"}\n"
"\n"
"kernel void preclean_nv12_uv(texture2d<float, access::read> inY [[texture(0)]],\n"
"                             texture2d<float, access::read> inUV [[texture(1)]],\n"
"                             texture2d<float, access::write> outUV [[texture(2)]],\n"
"                             uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = inUV.get_width(), h = inUV.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 uvDims = int2(w, h);\n"
"    int2 yDims = int2(inY.get_width(), inY.get_height());\n"
"    float2 uvc = inUV.read(gid).rg;\n"
"    float yc = inY.read(uint2(clamp(int2(gid) * 2, int2(0), yDims - 1))).r;\n"
"    float2 sum = float2(0.0f);\n"
"    float wSum = 0.0f;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            int2 np = clamp(int2(gid) + int2(dx, dy), int2(0), uvDims - 1);\n"
"            float2 uvn = inUV.read(uint2(np)).rg;\n"
"            float yn = inY.read(uint2(clamp(np * 2, int2(0), yDims - 1))).r;\n"
"            float dc = dot(uvn - uvc, uvn - uvc);\n"
"            float dl = yn - yc;\n"
"            float ws = (dx == 0 && dy == 0) ? 1.0f : 0.60f;\n"
"            float wt = ws * exp(-dc / 0.0085f - (dl * dl) / 0.018f);\n"
"            sum += uvn * wt;\n"
"            wSum += wt;\n"
"        }\n"
"    }\n"
"    outUV.write(float4(sum / wSum, 0, 1), gid);\n"
"}\n"
"\n"
"kernel void fg_luma_down2_rgba(texture2d<float, access::sample> inTex [[texture(0)]],\n"
"                               texture2d<float, access::write> outLuma [[texture(1)]],\n"
"                               uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outLuma.get_width(), h = outLuma.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 uv = (float2(gid) * 2.0f + 1.0f) / float2(inTex.get_width(), inTex.get_height());\n"
"    float3 c = clamp(inTex.sample(lin, uv).rgb, 0.0f, 1.0f);\n"
"    outLuma.write(float4(smaa_luma(c), 0.0f, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void fg_luma_down2(texture2d<float, access::sample> inLuma [[texture(0)]],\n"
"                          texture2d<float, access::write> outLuma [[texture(1)]],\n"
"                          uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outLuma.get_width(), h = outLuma.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 uv = (float2(gid) * 2.0f + 1.0f) / float2(inLuma.get_width(), inLuma.get_height());\n"
"    outLuma.write(float4(inLuma.sample(lin, uv).r, 0.0f, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"inline float3 luma_grad(texture2d<float, access::read> tex, int2 p, int2 dims) {\n"
"    float l  = tex.read(uint2(clamp(p, int2(0), dims - 1))).r;\n"
"    float lR = tex.read(uint2(clamp(p + int2( 1, 0), int2(0), dims - 1))).r;\n"
"    float lL = tex.read(uint2(clamp(p + int2(-1, 0), int2(0), dims - 1))).r;\n"
"    float lB = tex.read(uint2(clamp(p + int2( 0, 1), int2(0), dims - 1))).r;\n"
"    float lT = tex.read(uint2(clamp(p + int2( 0,-1), int2(0), dims - 1))).r;\n"
"    return float3(l, lR - lL, lB - lT);\n"
"}\n"
"\n"
"kernel void fg_flow_coarse(texture2d<float, access::read> srcLuma [[texture(0)]],\n"
"                           texture2d<float, access::read> dstLuma [[texture(1)]],\n"
"                           texture2d<float, access::write> outFlow [[texture(2)]],\n"
"                           uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outFlow.get_width(), h = outFlow.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(w, h);\n"
"    int2 c = int2(gid);\n"
"    float3 patch[9];\n"
"    float dstMean = 0.0f;\n"
"    int k = 0;\n"
"    for (int py = -1; py <= 1; py++) {\n"
"        for (int px = -1; px <= 1; px++) {\n"
"            float3 lg = luma_grad(dstLuma, c + int2(px, py), dims);\n"
"            dstMean += lg.x;\n"
"            patch[k++] = lg;\n"
"        }\n"
"    }\n"
"    dstMean *= (1.0f / 9.0f);\n"
"    int2 bestOff = int2(0);\n"
"    float bestCost = 1e9f;\n"
"    for (int dy = -6; dy <= 6; dy++) {\n"
"        // Seed the two shared columns. Shift before each dx, including the first.\n"
"        int2 rowBase = c + int2(0, dy);\n"
"        float3 sBuf[9];\n"
"        sBuf[1] = luma_grad(srcLuma, rowBase + int2(-7, -1), dims);\n"
"        sBuf[2] = luma_grad(srcLuma, rowBase + int2(-6, -1), dims);\n"
"        sBuf[4] = luma_grad(srcLuma, rowBase + int2(-7, 0), dims);\n"
"        sBuf[5] = luma_grad(srcLuma, rowBase + int2(-6, 0), dims);\n"
"        sBuf[7] = luma_grad(srcLuma, rowBase + int2(-7, 1), dims);\n"
"        sBuf[8] = luma_grad(srcLuma, rowBase + int2(-6, 1), dims);\n"
"        for (int dx = -6; dx <= 6; dx++) {\n"
"            sBuf[0] = sBuf[1];\n"
"            sBuf[1] = sBuf[2];\n"
"            sBuf[2] = luma_grad(srcLuma, rowBase + int2(dx + 1, -1), dims);\n"
"            sBuf[3] = sBuf[4];\n"
"            sBuf[4] = sBuf[5];\n"
"            sBuf[5] = luma_grad(srcLuma, rowBase + int2(dx + 1, 0), dims);\n"
"            sBuf[6] = sBuf[7];\n"
"            sBuf[7] = sBuf[8];\n"
"            sBuf[8] = luma_grad(srcLuma, rowBase + int2(dx + 1, 1), dims);\n"
"            float srcMean = 0.0f;\n"
"            srcMean += sBuf[0].x;\n"
"            srcMean += sBuf[1].x;\n"
"            srcMean += sBuf[2].x;\n"
"            srcMean += sBuf[3].x;\n"
"            srcMean += sBuf[4].x;\n"
"            srcMean += sBuf[5].x;\n"
"            srcMean += sBuf[6].x;\n"
"            srcMean += sBuf[7].x;\n"
"            srcMean += sBuf[8].x;\n"
"            srcMean *= (1.0f / 9.0f);\n"
"            float sad = 0.0f;\n"
"            for (int i = 0; i < 9; i++) {\n"
"                float dl = abs((patch[i].x - dstMean) - (sBuf[i].x - srcMean));\n"
"                float dg = abs(patch[i].y - sBuf[i].y) + abs(patch[i].z - sBuf[i].z);\n"
"                sad += dl + 0.85f * dg;\n"
"            }\n"
"            float cost = sad + 0.004f * length(float2(dx, dy));\n"
"            if (cost < bestCost) { bestCost = cost; bestOff = int2(dx, dy); }\n"
"        }\n"
"    }\n"
"    outFlow.write(float4(float2(bestOff), 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void fg_flow_refine(texture2d<float, access::read> srcLuma [[texture(0)]],\n"
"                           texture2d<float, access::read> dstLuma [[texture(1)]],\n"
"                           texture2d<float, access::sample> coarseFlow [[texture(2)]],\n"
"                           texture2d<float, access::write> outFlow [[texture(3)]],\n"
"                           uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outFlow.get_width(), h = outFlow.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 uv = (float2(gid) + 0.5f) / float2(w, h);\n"
"    int2 init = int2(round(coarseFlow.sample(lin, uv).xy * 2.0f));\n"
"    int2 dims = int2(w, h);\n"
"    int2 c = int2(gid);\n"
"    float3 patch[9];\n"
"    float dstMean = 0.0f;\n"
"    int k = 0;\n"
"    for (int py = -1; py <= 1; py++) {\n"
"        for (int px = -1; px <= 1; px++) {\n"
"            float3 lg = luma_grad(dstLuma, c + int2(px, py), dims);\n"
"            dstMean += lg.x;\n"
"            patch[k++] = lg;\n"
"        }\n"
"    }\n"
"    dstMean *= (1.0f / 9.0f);\n"
"    float same=0.f;\n"
"    for(int j=0;j<9;j++){\n"
"        int2 delta=int2(j%3-1,j/3-1);\n"
"        same+=abs(srcLuma.read(uint2(clamp(c+init+delta,int2(0),dims-1))).r-patch[j].x);\n"
"    }\n"
"    if(same<.003f) {\n"
"        outFlow.write(float4(float2(init),0.f,1.f),gid);\n"
"        return;\n"
"    }\n"
"    float sadGrid[5][5];\n"
"    int2 best = int2(0);\n"
"    float bestCost = 1e9f;\n"
"    for (int dy = -2; dy <= 2; dy++) {\n"
"        // Seed the two shared columns. Shift before each dx, including the first.\n"
"        int2 rowBase = c + init + int2(0, dy);\n"
"        float3 sBuf[9];\n"
"        sBuf[1] = luma_grad(srcLuma, rowBase + int2(-3, -1), dims);\n"
"        sBuf[2] = luma_grad(srcLuma, rowBase + int2(-2, -1), dims);\n"
"        sBuf[4] = luma_grad(srcLuma, rowBase + int2(-3, 0), dims);\n"
"        sBuf[5] = luma_grad(srcLuma, rowBase + int2(-2, 0), dims);\n"
"        sBuf[7] = luma_grad(srcLuma, rowBase + int2(-3, 1), dims);\n"
"        sBuf[8] = luma_grad(srcLuma, rowBase + int2(-2, 1), dims);\n"
"        for (int dx = -2; dx <= 2; dx++) {\n"
"            sBuf[0] = sBuf[1];\n"
"            sBuf[1] = sBuf[2];\n"
"            sBuf[2] = luma_grad(srcLuma, rowBase + int2(dx + 1, -1), dims);\n"
"            sBuf[3] = sBuf[4];\n"
"            sBuf[4] = sBuf[5];\n"
"            sBuf[5] = luma_grad(srcLuma, rowBase + int2(dx + 1, 0), dims);\n"
"            sBuf[6] = sBuf[7];\n"
"            sBuf[7] = sBuf[8];\n"
"            sBuf[8] = luma_grad(srcLuma, rowBase + int2(dx + 1, 1), dims);\n"
"            float srcMean = 0.0f;\n"
"            srcMean += sBuf[0].x;\n"
"            srcMean += sBuf[1].x;\n"
"            srcMean += sBuf[2].x;\n"
"            srcMean += sBuf[3].x;\n"
"            srcMean += sBuf[4].x;\n"
"            srcMean += sBuf[5].x;\n"
"            srcMean += sBuf[6].x;\n"
"            srcMean += sBuf[7].x;\n"
"            srcMean += sBuf[8].x;\n"
"            srcMean *= (1.0f / 9.0f);\n"
"            float sad = 0.0f;\n"
"            for (int i = 0; i < 9; i++) {\n"
"                float dl = abs((patch[i].x - dstMean) - (sBuf[i].x - srcMean));\n"
"                float dg = abs(patch[i].y - sBuf[i].y) + abs(patch[i].z - sBuf[i].z);\n"
"                sad += dl + 0.85f * dg;\n"
"            }\n"
"            sadGrid[dy + 2][dx + 2] = sad;\n"
"            float cost = sad + 0.008f * length(float2(dx, dy));\n"
"            if (cost < bestCost) { bestCost = cost; best = int2(dx, dy); }\n"
"        }\n"
"    }\n"
"    float2 sub = float2(0.0f);\n"
"    int bx = best.x + 2, by = best.y + 2;\n"
"    if (bx > 0 && bx < 4) {\n"
"        float d = sadGrid[by][bx - 1] + sadGrid[by][bx + 1] - 2.0f * sadGrid[by][bx];\n"
"        if (d > 1e-4f) sub.x = clamp(0.5f * (sadGrid[by][bx - 1] - sadGrid[by][bx + 1]) / d, -0.5f, 0.5f);\n"
"    }\n"
"    if (by > 0 && by < 4) {\n"
"        float d = sadGrid[by - 1][bx] + sadGrid[by + 1][bx] - 2.0f * sadGrid[by][bx];\n"
"        if (d > 1e-4f) sub.y = clamp(0.5f * (sadGrid[by - 1][bx] - sadGrid[by + 1][bx]) / d, -0.5f, 0.5f);\n"
"    }\n"
"    float2 flow = float2(init + best) + sub;\n"
"    outFlow.write(float4(flow, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void fg_flow_refine_half(texture2d<float, access::read> srcLuma [[texture(0)]],\n"
"                                texture2d<float, access::read> dstLuma [[texture(1)]],\n"
"                                texture2d<float, access::sample> coarseFlow [[texture(2)]],\n"
"                                texture2d<float, access::write> outFlow [[texture(3)]],\n"
"                                uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outFlow.get_width(), h = outFlow.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 uv = (float2(gid) + 0.5f) / float2(w, h);\n"
"    int2 init = int2(round(coarseFlow.sample(lin, uv).xy * 2.0f));\n"
"    int2 dims = int2(w, h);\n"
"    int2 c = int2(gid);\n"
"    float3 patch[9];\n"
"    float dstMean = 0.0f;\n"
"    int k = 0;\n"
"    for (int py = -1; py <= 1; py++) {\n"
"        for (int px = -1; px <= 1; px++) {\n"
"            float3 lg = luma_grad(dstLuma, c + int2(px, py), dims);\n"
"            dstMean += lg.x;\n"
"            patch[k++] = lg;\n"
"        }\n"
"    }\n"
"    dstMean *= (1.0f / 9.0f);\n"
"    float sadGrid[3][3];\n"
"    int2 best = int2(0);\n"
"    float bestCost = 1e9f;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            int2 off = init + int2(dx, dy);\n"
"            float3 sBuf[9];\n"
"            float srcMean = 0.0f;\n"
"            int idx = 0;\n"
"            for (int py = -1; py <= 1; py++) {\n"
"                for (int px = -1; px <= 1; px++) {\n"
"                    float3 lg = luma_grad(srcLuma, c + int2(px, py) + off, dims);\n"
"                    srcMean += lg.x;\n"
"                    sBuf[idx++] = lg;\n"
"                }\n"
"            }\n"
"            srcMean *= (1.0f / 9.0f);\n"
"            float sad = 0.0f;\n"
"            for (int i = 0; i < 9; i++) {\n"
"                float dl = abs((patch[i].x - dstMean) - (sBuf[i].x - srcMean));\n"
"                float dg = abs(patch[i].y - sBuf[i].y) + abs(patch[i].z - sBuf[i].z);\n"
"                sad += dl + 0.85f * dg;\n"
"            }\n"
"            sadGrid[dy + 1][dx + 1] = sad;\n"
"            float cost = sad + 0.010f * length(float2(dx, dy));\n"
"            if (cost < bestCost) { bestCost = cost; best = int2(dx, dy); }\n"
"        }\n"
"    }\n"
"    float2 sub = float2(0.0f);\n"
"    if (best.x == 0) {\n"
"        float d = sadGrid[best.y + 1][0] + sadGrid[best.y + 1][2] - 2.0f * sadGrid[best.y + 1][1];\n"
"        if (d > 1e-4f) sub.x = clamp(0.5f * (sadGrid[best.y + 1][0] - sadGrid[best.y + 1][2]) / d, -0.5f, 0.5f);\n"
"    }\n"
"    if (best.y == 0) {\n"
"        float d = sadGrid[0][best.x + 1] + sadGrid[2][best.x + 1] - 2.0f * sadGrid[1][best.x + 1];\n"
"        if (d > 1e-4f) sub.y = clamp(0.5f * (sadGrid[0][best.x + 1] - sadGrid[2][best.x + 1]) / d, -0.5f, 0.5f);\n"
"    }\n"
"    outFlow.write(float4(float2(init + best) + sub, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void fg_flow_bilateral(texture2d<float, access::read> inFlow [[texture(0)]],\n"
"                              texture2d<float, access::read> guideLuma [[texture(1)]],\n"
"                              texture2d<float, access::write> outFlow [[texture(2)]],\n"
"                              uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outFlow.get_width(), h = outFlow.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(w, h);\n"
"    int2 c = int2(gid);\n"
"    float2 fc = inFlow.read(gid).xy;\n"
"    float lc = guideLuma.read(gid).r;\n"
"    float2 fN4 = float2(0.0f);\n"
"    float wN4 = 0.0f;\n"
"    const int2 n4[4] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };\n"
"    for (int i = 0; i < 4; i++) {\n"
"        uint2 np = uint2(clamp(c + n4[i], int2(0), dims - 1));\n"
"        float wl = exp(-abs(guideLuma.read(np).r - lc) * 26.0f);\n"
"        fN4 += inFlow.read(np).xy * wl;\n"
"        wN4 += wl;\n"
"    }\n"
"    if (wN4 > 0.25f) {\n"
"        fN4 /= wN4;\n"
"        if (length(fc - fN4) > 2.5f) fc = fN4;\n"
"    }\n"
"    float2 sum = float2(0.0f);\n"
"    float wSum = 0.0f;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            uint2 sp = uint2(clamp(c + int2(dx, dy), int2(0), dims - 1));\n"
"            float2 fq = inFlow.read(sp).xy;\n"
"            float lq = guideLuma.read(sp).r;\n"
"            float ws = exp(-float(dx * dx + dy * dy) * 0.35f);\n"
"            float wl = exp(-abs(lq - lc) * 28.0f);\n"
"            float wf = exp(-length(fq - fc) * 0.55f);\n"
"            float wt = ws * wl * wf;\n"
"            sum += fq * wt;\n"
"            wSum += wt;\n"
"        }\n"
"    }\n"
"    outFlow.write(float4((wSum > 1e-5f) ? (sum / wSum) : fc, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"inline void veyra_sort2(thread float &a, thread float &b) { float lo = min(a, b); b = max(a, b); a = lo; }\n"
"inline float veyra_median9(thread float v[9]) {\n"
"    veyra_sort2(v[1], v[2]); veyra_sort2(v[4], v[5]); veyra_sort2(v[7], v[8]);\n"
"    veyra_sort2(v[0], v[1]); veyra_sort2(v[3], v[4]); veyra_sort2(v[6], v[7]);\n"
"    veyra_sort2(v[1], v[2]); veyra_sort2(v[4], v[5]); veyra_sort2(v[7], v[8]);\n"
"    veyra_sort2(v[0], v[3]); veyra_sort2(v[5], v[8]); veyra_sort2(v[4], v[7]);\n"
"    veyra_sort2(v[3], v[6]); veyra_sort2(v[1], v[4]); veyra_sort2(v[2], v[5]);\n"
"    veyra_sort2(v[4], v[7]); veyra_sort2(v[4], v[2]); veyra_sort2(v[6], v[4]);\n"
"    veyra_sort2(v[4], v[2]);\n"
"    return v[4];\n"
"}\n"
"\n"
"kernel void fg_flow_median(texture2d<float, access::read> inFlow [[texture(0)]],\n"
"                           texture2d<float, access::write> outFlow [[texture(1)]],\n"
"                           uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outFlow.get_width(), h = outFlow.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(w, h);\n"
"    int2 c = int2(gid);\n"
"    float vx[9], vy[9];\n"
"    int k = 0;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            float2 v = inFlow.read(uint2(clamp(c + int2(dx, dy), int2(0), dims - 1))).xy;\n"
"            vx[k] = v.x;\n"
"            vy[k] = v.y;\n"
"            k++;\n"
"        }\n"
"    }\n"
"    outFlow.write(float4(veyra_median9(vx), veyra_median9(vy), 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"// Port of Likely7/Veyra-NRVideo/shaders/FlowRefine.hlsl\n"
"kernel void fg_veyra_flow_refine(texture2d<float, access::read> rawFlow [[texture(0)]],\n"
"                                 texture2d<float, access::read> prevLuma [[texture(1)]],\n"
"                                 texture2d<float, access::read> currLuma [[texture(2)]],\n"
"                                 texture2d<float, access::read> reverseFlow [[texture(3)]],\n"
"                                 texture2d<float, access::write> refined [[texture(4)]],\n"
"                                 uint2 gid [[thread_position_in_grid]]) {\n"
"    uint flowW = refined.get_width(), flowH = refined.get_height();\n"
"    if (gid.x >= flowW || gid.y >= flowH) return;\n"
"    int2 limit = int2(flowW - 1u, flowH - 1u);\n"
"    int2 cellLimit = int2(rawFlow.get_width() - 1u, rawFlow.get_height() - 1u);\n"
"    int2 p = int2(gid);\n"
"    float current[9];\n"
"    for (int dy = 0; dy < 3; dy++) {\n"
"        for (int dx = 0; dx < 3; dx++) {\n"
"            current[dy * 3 + dx] = currLuma.read(uint2(clamp(p + int2(dx - 1, dy - 1), int2(0), limit))).r;\n"
"        }\n"
"    }\n"
"    int2 cell = p / 2;\n"
"    float2 rawCand[9];\n"
"    for (int k = 0; k < 9; k++) {\n"
"        int2 off = int2(k % 3 - 1, k / 3 - 1);\n"
"        rawCand[k] = rawFlow.read(uint2(clamp(cell + off, int2(0), cellLimit))).xy * 2.0f;\n"
"    }\n"
"    float tieBias = 0.004f;\n"
"    float2 best = rawCand[4];\n"
"    float bestCost = 0.0f;\n"
"    {\n"
"        int2 q = p + int2(round(best));\n"
"        for (int j = 0; j < 9; j++) {\n"
"            bestCost += abs(current[j] - prevLuma.read(uint2(clamp(q + int2(j % 3 - 1, j / 3 - 1), int2(0), limit))).r);\n"
"        }\n"
"        bestCost /= 9.0f;\n"
"    }\n"
"    // A competing match pays tieBias even at perfect agreement.\n"
"    if(bestCost<=tieBias) {\n"
"        int2 back=clamp(int2(floor((float2(p)+.5f+best)*.5f)),int2(0),cellLimit);\n"
"        refined.write(float4(best,bestCost,length(best+2.f*reverseFlow.read(uint2(back)).xy)),gid);\n"
"        return;\n"
"    }\n"
"    for (int k = 0; k < 9; k++) {\n"
"        if (k == 4) continue;\n"
"        float2 v = rawCand[k];\n"
"        bool dup = all(abs(v - rawCand[4]) < 0.05f);\n"
"        for (int s = 0; s < k && !dup; s++) {\n"
"            if (s != 4 && all(abs(v - rawCand[s]) < 0.05f)) dup = true;\n"
"        }\n"
"        if (dup) continue;\n"
"        int2 q = p + int2(round(v));\n"
"        float cost = 0.0f;\n"
"        for (int j = 0; j < 9; j++) {\n"
"            cost += abs(current[j] - prevLuma.read(uint2(clamp(q + int2(j % 3 - 1, j / 3 - 1), int2(0), limit))).r);\n"
"        }\n"
"        cost = cost / 9.0f + tieBias;\n"
"        if (cost < bestCost) { bestCost = cost; best = v; }\n"
"    }\n"
"    float vx[9], vy[9];\n"
"    for (int m = 0; m < 9; m++) { vx[m] = rawCand[m].x; vy[m] = rawCand[m].y; }\n"
"    float2 med = float2(veyra_median9(vx), veyra_median9(vy));\n"
"    if (any(abs(med - best) >= 0.5f)) {\n"
"        int2 q = p + int2(round(med));\n"
"        float cost = 0.0f;\n"
"        for (int j = 0; j < 9; j++) {\n"
"            cost += abs(current[j] - prevLuma.read(uint2(clamp(q + int2(j % 3 - 1, j / 3 - 1), int2(0), limit))).r);\n"
"        }\n"
"        cost = cost / 9.0f + tieBias;\n"
"        if (cost < bestCost) { bestCost = cost; best = med; }\n"
"    }\n"
"    int2 back = clamp(int2(floor((float2(p) + 0.5f + best) * 0.5f)), int2(0), cellLimit);\n"
"    float disagreement = length(best + reverseFlow.read(uint2(back)).xy * 2.0f);\n"
"    refined.write(float4(best, bestCost, disagreement), gid);\n"
"}\n"
"\n"
"// Port of Likely7/Veyra-NRVideo/shaders/FlowFill.hlsl\n"
"kernel void fg_veyra_flow_fill(texture2d<float, access::read> refined [[texture(0)]],\n"
"                               texture2d<float, access::sample> currColor [[texture(1)]],\n"
"                               texture2d<float, access::write> outFlow [[texture(2)]],\n"
"                               uint2 gid [[thread_position_in_grid]]) {\n"
"    uint flowW = outFlow.get_width(), flowH = outFlow.get_height();\n"
"    if (gid.x >= flowW || gid.y >= flowH) return;\n"
"    int2 p = int2(gid);\n"
"    float4 own = refined.read(gid);\n"
"    const float threshold = 0.045f;\n"
"    const float consistencyThreshold = 2.0f;\n"
"    const float sourceThreshold = 1.0f;\n"
"    const float distanceWeight = 0.008f;\n"
"    bool needFill = (own.z > threshold || own.w > consistencyThreshold);\n"
"    if (!needFill) { outFlow.write(float4(own.xy, 0.0f, 1.0f), gid); return; }\n"
"\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 invFlow = 1.0f / float2(flowW, flowH);\n"
"    float3 colour = clamp(currColor.sample(lin, (float2(p) + 0.5f) * invFlow).rgb, 0.0f, 1.0f);\n"
"    const int2 kDirs[8] = { int2(1,0), int2(-1,0), int2(0,1), int2(0,-1), int2(1,1), int2(-1,1), int2(1,-1), int2(-1,-1) };\n"
"    const int kRadii[9] = { 2, 4, 8, 12, 16, 24, 32, 48, 64 };\n"
"    float bestScore = 1e9f;\n"
"    float2 vec = own.xy;\n"
"    for (int r = 0; r < 9; r++) {\n"
"        float radiusPenalty = distanceWeight * float(kRadii[r]);\n"
"        if (radiusPenalty >= bestScore) break;\n"
"        for (int d = 0; d < 8; d++) {\n"
"            int2 q = p + kDirs[d] * kRadii[r];\n"
"            if (q.x < 0 || q.y < 0 || q.x >= int(flowW) || q.y >= int(flowH)) continue;\n"
"            float4 cand = refined.read(uint2(q));\n"
"            if (cand.z > threshold || cand.w > sourceThreshold) continue;\n"
"            float3 cQ = clamp(currColor.sample(lin, (float2(q) + 0.5f) * invFlow).rgb, 0.0f, 1.0f);\n"
"            float score = 3.f * abs(cQ.r - colour.r) + radiusPenalty;\n"
"            if (score < bestScore) { bestScore = score; vec = cand.xy; }\n"
"        }\n"
"    }\n"
"    outFlow.write(float4(vec, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"\n"
"\n"
"// Estimate translation, in-plane rotation and zoom from separated flow samples.\n"
"// Fit in half-resolution pixels. Score against image data, not just flow consensus:\n"
"// a foreground object can have more reliable local flow than the background.\n"
"// Exact perspective displacement from the velocity at the screen centre\n"
"// for a rotation about an axis parallel to the image plane.\n"
"inline float2 cameraLens(float2 n, float2 v, float2 q, float radius) {\n"
"    float z=dot(n,q);\n"
"    float2 side=(n*dot(v,q)-v*z)*.5f/radius;\n"
"    return ((n+v/radius)*z+side)/max(.55f,1.f-z/radius);\n"
"}\n"
"inline float2 similarity(float2 p, float2 coeff) {\n"
"    return p*coeff.x + float2(-p.y,p.x)*coeff.y;\n"
"}\n"
"kernel void fg_camera(texture2d<float, access::sample> prev [[texture(0)]],\n"
"                      texture2d<float, access::sample> curr [[texture(1)]],\n"
"                      texture2d<float, access::sample> flow [[texture(2)]],\n"
"                      texture2d<float, access::sample> prevSmall [[texture(3)]],\n"
"                      texture2d<float, access::sample> currSmall [[texture(4)]],\n"
"                      device float4 *camera [[buffer(0)]],\n"
"                      device const float4 *prior [[buffer(1)]],\n"
"                      uint i [[thread_index_in_threadgroup]]) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 size=float2(flow.get_width(),flow.get_height());\n"
"    float2 jitter=fract(float(i)*float2(.75488f,.56984f))-.5f;\n"
"    float2 uv=(float2(i%16,i/16)+.5f+.81f*jitter)/16.f;\n"
"    float2 f=flow.sample(lin,uv).xy;\n"
"    float c=curr.sample(lin,uv).r;\n"
"    float d=abs(c-prev.sample(lin,uv).r);\n"
"    float compensated=min(d,abs(c-prev.sample(lin,uv+f/size).r));\n"
"    threadgroup float4 points[256], models[256], totals[256];\n"
"    threadgroup float2 scores[256], lens[256];\n"
"    float radius=size.x*.5f;\n"
"    points[i]=float4((uv-.5f)*size,f);\n"
"    totals[i]=float4(d,compensated,step(.10f,compensated),min(d,.12f));\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    // Include a stationary hypothesis and integer translations for pixel-aligned pans.\n"
"    float2 v=i==0?float2(0.f):f, k=0.f;\n"
"    if(i%4==1) v=round(v*2.f)*.5f;\n"
"    if(i%4>=2){\n"
"        float4 other=points[i ^ (i%4==2? 0x88u:0x9du)];\n"
"        float2 delta=other.xy-points[i].xy;\n"
"        float2 df=other.zw-f;\n"
"        k=float2(dot(delta,df),dot(float2(-delta.y,delta.x),df))/max(dot(delta,delta),1.f);\n"
"        if(length(k)>.32f) k=0.f;\n"
"        v-=similarity(points[i].xy,k);\n"
"    }\n"
"    // Include pinhole camera sweeps. For small yaw/pitch the displacement\n"
"    // grows quadratically with distance from the optical axis. Keep the\n"
"    // measured motion at the seed point while varying the field of view.\n"
"    float2 q=0.f;\n"
"    if(i>0 && i%4==0){\n"
"        float gain=.20f+.19f*float((i>>2)&3);\n"
"        float2 n=points[i].xy/radius;\n"
"        v=f-n*(gain*dot(n,f)/(1.f+gain*dot(n,n)));\n"
"        q=gain*v;\n"
"    }\n"
"    lens[i]=q;\n"
"    models[i]=float4(v,k);\n"
"    float cost=0.f;\n"
"    for(uint r=0;r<192;r++){\n"
"        uint idx=(r*103u+27u)&255u;\n"
"        float2 p=points[idx].xy;\n"
"        float2 src=(p+v+similarity(p,k)+cameraLens(p/radius,v,q,radius))/size+.5f;\n"
"        float err=abs(curr.sample(lin,p/size+.5f).r-prev.sample(lin,src).r);\n"
"        cost+=any(src<0.f)||any(src>1.f) ? .06f : min(err,.12f);\n"
"    }\n"
"    scores[i]=float2(cost/192.f+.00001f*length(v)+.003f*length(k)+.0001f*length(q),float(i));\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    for(uint stride=128;stride;stride>>=1){\n"
"        if(i<stride) {\n"
"            totals[i]+=totals[i+stride];\n"
"            if(scores[i+stride].x<scores[i].x) scores[i]=scores[i+stride];\n"
"        }\n"
"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    }\n"
"    float4 best=models[uint(scores[0].y)];\n"
"    float4 avg=totals[0]/256.f;\n"
"    float2 curve=lens[uint(scores[0].y)];\n"
"    float2 bestCurve=curve;\n"
"    threadgroup float4 lensStats[256];\n"
"    // Centred quadratic terms separate optical-axis motion and perspective.\n"
"    float2 centre=float2(1.f,pow(size.y/size.x,2.f))/3.f;\n"
"    // Robust subpixel alignment. All lanes evaluate the same model on a\n"
"    // stratified set of points. Outliers and newly exposed edges get less weight.\n"
"    // Keep the lowest validation loss, including the unmodified seed.\n"
"    // Use existing lower-resolution luma for large motion, then select\n"
"    // on full-resolution evidence. Never compare losses across scales.\n"
"    bool wide=length(best.xy)>radius*.058f && avg.w>.036f && (length(best.xy)>.07f*radius || scores[0].x>avg.w*.47f);\n"
"    if(wide){\n"
"        // Jointly search angular motion, focal length, zoom and roll.\n"
"        // Match coarse luma before subpixel refinement. The initial solution\n"
"        // participates so a broad search cannot veto an already strong fit.\n"
"        float2 trans=best.xy, rot=best.zw, radial=curve;\n"
"        if(i>0){\n"
"            float gain=.20f+.235f*float(i&3u);\n"
"            trans*=1.f-.042f*float((i>>2)&3u);\n"
"            radial=trans*gain;\n"
"            float2 normal=float2(-trans.y,trans.x);\n"
"            trans+=normal*((float((i>>4)&3u)-1.5f)*.066f);\n"
"            float roll=(float((i>>6)&3u)-1.5f)*.33f;\n"
"            rot.y=roll*trans.x/radius;\n"
"            rot.x=mix(rot.x,-dot(trans,radial)/(radius*radius),.65f);\n"
"        }\n"
"        float cost=0.f;\n"
"        for(uint j=0;j<192;j++){\n"
"            float2 xy=points[(j*103u+27u)&255u].xy;\n"
"            float2 u=xy/size+.5f;\n"
"            float2 target=u+(trans+similarity(xy,rot)+cameraLens(xy/radius,trans,radial,radius))/size;\n"
"            float e=abs(currSmall.sample(lin,u).r-prevSmall.sample(lin,target).r);\n"
"            cost+=any(target<0.f)||any(target>1.f) ? .056f : min(e,.12f);\n"
"        }\n"
"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"        models[i]=float4(trans,rot);\n"
"        lens[i]=radial;\n"
"        scores[i]=float2(cost+float(i>0)*.35f,float(i));\n"
"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"        for(uint stride=128;stride;stride>>=1){\n"
"            if(i<stride && scores[i+stride].x<scores[i].x)scores[i]=scores[i+stride];\n"
"            threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"        }\n"
"        best=models[uint(scores[0].y)];curve=lens[uint(scores[0].y)];\n"
"        bestCurve=curve;\n"
"    }\n"
"    float4 attempt=best;\n"
"    float low=1e10f;\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    for(uint pass=0;pass<(wide?22u:14u);pass++){\n"
"        bool coarse=wide && pass<8;\n"
"        float4 extra=0.f;\n"
"        float4 rhs=0.f, diag=0.f;\n"
"        float loss=0.f;\n"
"        for(uint j=0;j<6;j++){\n"
"            float2 u=(float2(i%16,i/16)+fract(float2(.37f,.59f)*float(j)+float2(.21f,.31f)+float(i)*float2(.75488f,.56984f)))/16.f;\n"
"            float2 n=(u-.5f)*size/radius;\n"
"            float2 z=u+(attempt.xy+similarity(n,attempt.zw*radius)+cameraLens(n,attempt.xy,curve,radius))/size;\n"
"            float e=coarse?currSmall.sample(lin,u).r-prevSmall.sample(lin,z).r:curr.sample(lin,u).r-prev.sample(lin,z).r;\n"
"            bool inside=all(z>.003f)&&all(z<.997f);\n"
"            loss+=inside?min(abs(e),.10f):.05f;\n"
"            float2 dx=float2(.55f,0.f)/size,dy=float2(0.f,.55f)/size;\n"
"            float2 g=coarse?float2(prevSmall.sample(lin,z+dx*4).r-prevSmall.sample(lin,z-dx*4).r,\n"
"                                   prevSmall.sample(lin,z+dy*4).r-prevSmall.sample(lin,z-dy*4).r)/1.1f:\n"
"                            float2(prev.sample(lin,z+dx).r-prev.sample(lin,z-dx).r,\n"
"                                   prev.sample(lin,z+dy).r-prev.sample(lin,z-dy).r)/1.1f;\n"
"            float4 jac=float4(g,dot(g,n),dot(g,float2(-n.y,n.x)));\n"
"            float wt=inside?1.f/(.001f+dot(g,g)+2.f*e*e):0.f;\n"
"            float2 radial=n*dot(n,g)-centre*g;\n"
"            extra+=wt*float4(e*radial,radial*radial);\n"
"            rhs+=wt*e*jac;\n"
"            diag+=wt*jac*jac;\n"
"        }\n"
"        lensStats[i]=extra;\n"
"        totals[i]=rhs;\n"
"        models[i]=diag;\n"
"        scores[i]=float2(loss,0.f);\n"
"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"        for(uint stride=128;stride;stride>>=1){\n"
"            if(i<stride){\n"
"                totals[i]+=totals[i+stride];\n"
"                models[i]+=models[i+stride];\n"
"                lensStats[i]+=lensStats[i+stride];\n"
"                scores[i]+=scores[i+stride];\n"
"            }\n"
"            threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"        }\n"
"        if(!coarse && scores[0].x<low){best=attempt;low=scores[0].x;bestCurve=curve;}\n"
"        float4 step4=clamp(totals[0]/(models[0]+1.5f),-1.f,1.f);\n"
"        float2 dq=clamp(lensStats[0].xy/(lensStats[0].zw+.4f),-2.f,2.f)*.84f;\n"
"        if(length(curve)<.001f && length(best.xy)<radius*.026f)dq=0.f;\n"
"        if(coarse){dq*=3.2f;step4*=3.2f;}\n"
"        curve+=dq;\n"
"        attempt.xy-=centre*dq;\n"
"        attempt+=step4*float4(.82f,.82f,.82f/radius,.82f/radius);\n"
"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    }\n"
"    curve=bestCurve;\n"
"    float2 centerUV=.5f+(float2(i%16,i/16)-7.5f)*1.1f/size;\n"
"    float2 dx=float2(2.2f,0.f)/size,dy=float2(0.f,2.2f)/size;\n"
"    float2 peak=float2(curr.sample(lin,centerUV).r,prev.sample(lin,centerUV).r);\n"
"    float2 ring=0.f;\n"
"    for(int k=0;k<4;k++){\n"
"        float2 s=centerUV+(k==0?dx:k==1?-dx:k==2?dy:-dy);\n"
"        ring+=float2(curr.sample(lin,s).r,prev.sample(lin,s).r);\n"
"    }\n"
"    float2 ridge=peak-ring*.25f;\n"
"    float reticle=step(.12f,min(ridge.x,ridge.y));\n"
"    float2 point=points[i].xy;\n"
"    float2 predicted=best.xy+similarity(point,best.zw)+cameraLens(point/radius,best.xy,curve,radius);\n"
"    float2 dst=uv+predicted/size;\n"
"    float resid=abs(c-prev.sample(lin,dst).r);\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    // A single colour edge can also belong to a flat moving background.\n"
"    // Count patches where a slower trajectory beats the camera fit over\n"
"    // multiple taps. Use the existing reduction (scores is no longer live).\n"
"    float votes=0.f;\n"
"    if(all(dst>.025f) && all(dst<.975f) && length(predicted)>3.f && resid>.035f){\n"
"        float2 slow=length(f)<.72f*length(predicted)?f:float2(0.f);\n"
"        float evidence=0.f;\n"
"        for(int k=0;k<5;k++){\n"
"            float2 off=float2(k==0?-1:k==1?1:0,k==2?-1:k==3?1:0)*4.f/size;\n"
"            float y=curr.sample(lin,uv+off).r;\n"
"            float cameraError=abs(y-prev.sample(lin,dst+off).r);\n"
"            float localError=abs(y-prev.sample(lin,uv+off+slow/size).r);\n"
"            evidence+=step(localError+.030f,cameraError);\n"
"        }\n"
"        votes=step(3.f,evidence);\n"
"    }\n"
"    scores[i].x=votes;\n"
"    totals[i]=float4(min(resid,.12f),step(size.x*.008f,length(f)),reticle,all(dst>=0.f)&&all(dst<=1.f)?step(.105f,resid):0.f);\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    for(uint stride=128;stride;stride>>=1){\n"
"        if(i<stride){totals[i]+=totals[i+stride];scores[i].x+=scores[i+stride].x;}\n"
"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    }\n"
"    if(i==0){\n"
"        float score=clamp(1.f-totals[0].x/max(256.f*avg.w,.001f),0.f,1.f);\n"
"        bool cut=avg.x>.145f && (avg.y>.118f || avg.z>.53f) && score<.35f;\n"
"        camera[0]=float4(best.xy,score,cut?1.f:0.f);\n"
"        camera[1]=float4(best.zw,curve);\n"
"        // A roll about the optical axis has fast corners and a slow centre.\n"
"        // Leave that case to the existing rotation fit. For weak global fits,\n"
"        // fall back to the fraction of independently observed large vectors.\n"
"        float fastShare=totals[0].y/256.f;\n"
"        if(score>.28f && abs(best.w)>.0035f && length(best.xy)<size.x*.022f && (length(curve)<2.f || length(best.xy)<abs(best.w)*radius*2.f))fastShare=0.f;\n"
"        camera[2]=float4(totals[0].w/256.f,fastShare,size);\n"
"        bool exactTranslation=length(curve)<.01f && length(best.zw)*radius<.05f &&\n"
"            length(best.xy-round(best.xy))<.035f && score>.58f;\n"
"        camera[3]=float4(totals[0].z,exactTranslation?1.f:0.f,scores[0].x,0.f);\n"
"        // Acceleration of the camera model at FIXED image coordinates.\n"
"        // Never fit across cuts, missing input frames or GPU overload.\n"
"        float4 dv=best-float4(prior[0].xy,prior[1].xy);\n"
"        float2 dq=curve-prior[1].zw;\n"
"        float mag=length(dv.xy)+radius*length(dv.zw);\n"
"        float strength=smoothstep(.32f,.92f,mag)*smoothstep(.33f,.58f,min(score,prior[0].z))*\n"
"            (1.f-smoothstep(radius*.024f,radius*.052f,mag));\n"
"        // A sharp start or brake can cross a sample interval. Extend the\n"
"        // acceleration correction only along a well-supported perspective\n"
"        // sweep. Never extrapolate past a stationary endpoint or across a cut.\n"
"        float speed=length(best.xy), last=length(prior[0].xy);\n"
"        float speedStep=abs(speed-last);\n"
"        float supported=smoothstep(.48f,.65f,min(score,prior[0].z))*\n"
"                        smoothstep(.016f,.038f,length(dq)/radius)*\n"
"                        smoothstep(.007f,.018f,speed/radius);\n"
"        float parallel=dot(best.xy,dv.xy)/max(.001f,speed*length(dv.xy));\n"
"        float radial=dot(dq,dv.xy)/max(.001f,length(dq)*length(dv.xy));\n"
"        // Starts and reversals are ambiguous with only two frames.\n"
"        // Require motion in the same direction, a similar focal length,\n"
"        // and a sustained slowdown from a fast pan.\n"
"        float same=dot(best.xy,prior[0].xy)/max(.001f,speed*last);\n"
"        float trust=supported*smoothstep(.80f,.98f,-parallel)*smoothstep(.72f,.94f,radial)*\n"
"                    smoothstep(.85f,.97f,same)*smoothstep(.28f,.47f,speed/max(last,.01f));\n"
"        float plateau=1.f-smoothstep(.12f,.37f,abs(speed-speedStep)/max(speedStep,.01f));\n"
"        float lensMatch=1.f-smoothstep(.12f,.40f,abs(length(curve)/max(speed,.01f)-length(prior[1].zw)/max(last,.01f)));\n"
"        float brakeSupport=smoothstep(.40f,.61f,min(score,prior[0].z))*smoothstep(.012f,.026f,last/radius)*\n"
"                           smoothstep(.83f,.98f,same)*smoothstep(.70f,.97f,radial)*plateau*lensMatch;\n"
"        // A previous deceleration indicates a ramp. Avoid interpreting\n"
"        // another speed reduction as a stop halfway through this interval.\n"
"        float cruise=prior[5].w;\n"
"        brakeSupport*=cruise;\n"
"        plateau*=cruise;\n"
"        strength=max(strength,max(trust*(1.f+plateau*2.75f),3.7f*brakeSupport));\n"
"        trust=max(trust,brakeSupport);\n"
"        float onset=smoothstep(.51f,.69f,min(score,prior[0].z))*\n"
"            (1.f-smoothstep(.002f,.006f,last/radius))*smoothstep(.012f,.026f,speed/radius)*\n"
"            (1.f-smoothstep(.043f,.068f,speed/radius))*smoothstep(.45f,.83f,radial);\n"
"        float pitch=length(curve)/max(.001f,speed);\n"
"        onset*=smoothstep(.32f,.48f,pitch)*(1.f-smoothstep(1.05f,1.35f,pitch));\n"
"        strength=max(strength,2.f*onset);\n"
"        trust=max(trust,onset);\n"
"        if(cut || prior[0].w>.5f)strength=0.f;\n"
"        // A rigid pan that loses half its displacement in a single pair\n"
"        // can stop inside this exposure interval. Ignore turns and parallax.\n"
"        float ratio=speed/max(last,.001f);\n"
"        float straight=1.f-smoothstep(.04f,.18f,(length(curve)+length(prior[1].zw))/max(last,.001f));\n"
"        float abrupt=(1.f-smoothstep(.025f,.105f,abs(ratio-.5f)))*smoothstep(.97f,.998f,same);\n"
"        float support=smoothstep(.44f,.68f,min(score,prior[0].z))*smoothstep(3.f,8.f,last);\n"
"        float brake=cut || prior[0].w>.5f ? 0.f : straight*abrupt*support*cruise;\n"
"        camera[3].w=brake;\n"
"        // The global fit loses its score at rest. Test displacement and\n"
"        // uncompensated residual as well, so moving objects remain independent.\n"
"        float span=length(best.xy)+length(best.zw)*radius+length(curve);\n"
"        float still=(1.f-smoothstep(.04f,.25f,span))*(1.f-smoothstep(.004f,.026f,avg.w));\n"
"        strength*=1.f-still;\n"
"        float stability=1.f-smoothstep(.04f,.20f,length(dv.xy)/max(1.f,speed));\n"
"        if(cut || prior[0].w>.5f || score<.35f) stability=0.f;\n"
"        camera[4]=dv*strength;\n"
"        camera[5]=float4(dq*strength*(max(trust,1.f-smoothstep(3.f,10.f,length(dq)))),still,stability);\n"
"    }\n"
"}\n"
"\n"
"kernel void fg_motion_aa(texture2d<float, access::sample> flow [[texture(0)]],\n"
"                         texture2d<float, access::write> motion [[texture(1)]],\n"
"                         texture2d<float, access::sample> reverseFlow [[texture(2)]],\n"
"                         constant float2 &size [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 uv=(float2(gid)+.5f)/float2(motion.get_width(),motion.get_height());\n"
"    float2 scale=size/float2(flow.get_width(),flow.get_height());\n"
"    // Flow maps current to previous. Test the return trip at the landing point.\n"
"    float2 mv=flow.sample(lin,uv).xy*scale;\n"
"    float2 back=reverseFlow.sample(lin,uv+mv/size).xy*scale;\n"
"    float cycle=length(mv+back);\n"
"    float confidence=1.f-smoothstep(.75f,3.f+.025f*length(mv),cycle);\n"
"    motion.write(float4(mv,confidence,1.f),gid);\n"
"}\n"
"\n"
"kernel void fg_ui_mask(texture2d<float, access::read> prevLuma [[texture(0)]],\n"
"                       texture2d<float, access::read> currLuma [[texture(1)]],\n"
"                       texture2d<float, access::read> fwdFlow [[texture(2)]],\n"
"                       texture2d<float, access::read> prevMask [[texture(3)]],\n"
"                       texture2d<float, access::write> outMask [[texture(4)]],\n"
"                    device const float4 *camera [[buffer(0)]],\n"
"                    constant uint &valid [[buffer(1)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outMask.get_width(), h = outMask.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(w, h);\n"
"    int2 c = int2(gid);\n"
"    // A second channel tracks screen-space glyphs independently of low flow.\n"
"    // Require coincident contrast and phase, not just temporal stability.\n"
"    float hi=0.f,lo=1.f,still=0.f;\n"
"    float dLocal = 0.0f;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            uint2 sp = uint2(clamp(c + int2(dx, dy), int2(0), dims - 1));\n"
"            float2 l=float2(prevLuma.read(sp).r,currLuma.read(sp).r);\n"
"            float d=abs(l.x-l.y);\n"
"            dLocal=max(dLocal,d);\n"
"            if(d<.070f) {\n"
"                hi=max(hi,min(l.x,l.y));\n"
"                lo=min(lo,max(l.x,l.y));\n"
"                still+=1.f;\n"
"            }\n"
"        }\n"
"    }\n"
"    float fNeigh = 0.0f;\n"
"    for (int dy = -4; dy <= 4; dy += 2) {\n"
"        for (int dx = -4; dx <= 4; dx += 2) {\n"
"            uint2 sp = uint2(clamp(c + int2(dx, dy), int2(0), dims - 1));\n"
"            fNeigh = max(fNeigh, length(fwdFlow.read(sp).xy));\n"
"        }\n"
"    }\n"
"    if(camera[0].w>0.5f){outMask.write(float4(0.f),gid);return;}\n"
"    float prevConf = valid ? prevMask.read(gid).r : 0.f;\n"
"    // Stationary high contrast strokes over a moving, partially transparent background.\n"
"    float dc=abs(prevLuma.read(gid).r-currLuma.read(gid).r);\n"
"    uint2 l=uint2(max(c-int2(1,0),int2(0))), u=uint2(max(c-int2(0,1),int2(0)));\n"
"    float2 ep=prevLuma.read(gid).rr-float2(prevLuma.read(l).r,prevLuma.read(u).r);\n"
"    float2 ec=currLuma.read(gid).rr-float2(currLuma.read(l).r,currLuma.read(u).r);\n"
"    bool stroke=dc<0.043f && dot(ep,ec)>0.013f && length(ep-ec)<0.078f;\n"
"    float conf = prevConf;\n"
"    if ((stroke || dLocal < 0.032f) && fNeigh > 0.75f) {\n"
"        conf = min(1.0f, prevConf + 0.35f);\n"
"    } else if (dLocal < 0.025f) {\n"
"        conf = prevConf * 0.92f;\n"
"    } else {\n"
"        conf = max(0.0f, prevConf - 0.35f);\n"
"    }\n"
"    if(dLocal<.014f && dc<.01f && camera[0].z<.82f) conf=max(conf,.52f);\n"
"    float span=hi-lo;\n"
"    float glyph=smoothstep(.20f,.38f,span)*smoothstep(3.f,6.f,still);\n"
"    if(valid && span>.095f && still>=3.f)\n"
"        glyph=max(glyph,prevMask.read(gid).g*.72f);\n"
"    outMask.write(float4(conf, glyph, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"// Only look near screen centre. A thin stationary stroke has a pair of\n"
"// opposite edges with the same polarity in both originals. This also handles\n"
"// a translucent sight on a moving background without assuming a specific shape.\n"
"inline float2 fgRidge(texture2d<float, access::sample> tex,float2 u,float2 delta,float l){\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 x=float2(delta.x,0.f),y=float2(0.f,delta.y);\n"
"    float2 a=l-float2(smaa_luma(tex.sample(lin,u+x).rgb),smaa_luma(tex.sample(lin,u+y).rgb));\n"
"    float2 b=l-float2(smaa_luma(tex.sample(lin,u-x).rgb),smaa_luma(tex.sample(lin,u-y).rgb));\n"
"    return select(float2(0.f),sign(a)*min(abs(a),abs(b)),a*b>0.f);\n"
"}\n"
"inline bool fgStroke(texture2d<float, access::sample> prev,texture2d<float, access::sample> curr,\n"
"                     float2 u,float2 dims){\n"
"    float2 d=abs((u-.5f)*dims);\n"
"    if(max(d.x,d.y)>dims.y*.046f) return false;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float a=smaa_luma(prev.sample(lin,u).rgb),b=smaa_luma(curr.sample(lin,u).rgb);\n"
"    if(abs(a-b)>.24f)return false;\n"
"    float2 delta=max(2.6f,.0042f*dims.y)/dims;\n"
"    float2 e=fgRidge(prev,u,delta,a), f=fgRidge(curr,u,delta,b);\n"
"    float2 both=select(float2(0.f),min(abs(e),abs(f)),e*f>0.f);\n"
"    return max(both.x,both.y)>.092f+.3f*abs(a-b);\n"
"}\n"
"inline float3 fgGuard(texture2d<float, access::sample> prev,texture2d<float, access::sample> curr,\n"
"                      float2 u,float2 delta,float3 a,float3 b,float3 value) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float3 lo=min(a,b),hi=max(a,b);\n"
"    float outside=abs(smaa_luma(value-clamp(value,lo,hi)))*1.732f;\n"
"    if(outside<.105f || length(a-b)>.40f)return value;\n"
"    float2 dx=float2(delta.x,0.f),dy=float2(0.f,delta.y);\n"
"    for(int k=0;k<4;k++){\n"
"        float2 p=u+(k==0?dx:k==1?-dx:k==2?dy:-dy);\n"
"        float3 x=prev.sample(lin,p).rgb,y=curr.sample(lin,p).rgb;\n"
"        lo=min(lo,min(x,y));hi=max(hi,max(x,y));\n"
"    }\n"
"    float3 safe=clamp(value,lo-.022f,hi+.022f);\n"
"    float w=smoothstep(.04f,.20f,length(value-safe))*(1.f-smoothstep(.20f,.65f,length(hi-lo)));\n"
"    float3 nearColor=clamp(value,min(a,b)-.028f,max(a,b)+.028f);\n"
"    float spike=smoothstep(.20f,.46f,length(nearColor-value))*(1.f-smoothstep(.15f,.41f,length(a-b)));\n"
"    safe=mix(safe,nearColor,spike);\n"
"    w=max(w,spike);\n"
"    return mix(value,safe,w);\n"
"}\n"
"\n"
"// Search for a second, short motion independent of the pyramid and camera.\n"
"// Sample both originals about the same midpoint. A patch must agree in\n"
"// colour as well as brightness. Clipping limits occluders at its boundary.\n"
"inline float fgPatch(texture2d<float, access::sample> a, texture2d<float, access::sample> b,\n"
"                     float2 uv, float2 du, float2 v, float t, float limit=-1.f) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 pa=uv+t*v*du, pb=uv-(1.f-t)*v*du;\n"
"    float sum=0.f;\n"
"    for(int k=0;k<5;k++){\n"
"        float2 offset=float2(k==0?-1:k==1?1:0,k==2?-1:k==3?1:0)*du*4.f;\n"
"        float3 diff=abs(a.sample(lin,pa+offset).rgb-b.sample(lin,pb+offset).rgb);\n"
"        sum+=min(.14f,max(diff.r,max(diff.g,diff.b)));\n"
"        // Optional bound for competing surface seeds. Two taps can already\n"
"        // lose the comparison. Every remaining term and the penalty are nonnegative.\n"
"        if(k==1 && limit>=0.f && sum*.2f>limit)return sum*.2f;\n"
"    }\n"
"    return sum*.2f;\n"
"}\n"
"kernel void fg_short_motion(texture2d<float, access::sample> prev [[texture(0)]],\n"
"                            texture2d<float, access::sample> curr [[texture(1)]],\n"
"                            texture2d<float, access::write> field [[texture(2)]],\n"
"                            constant float &t [[buffer(0)]], device const float4 *camera [[buffer(1)]],\n"
"                            constant uint &options [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {\n"
"    float2 grid=float2(field.get_width(),field.get_height());\n"
"    if(any(float2(gid)>=grid))return;\n"
"    if(camera[0].w>.5f || camera[2].y<.12f || (camera[3].y<.5f && camera[0].z>.72f && camera[2].x<.010f)) { field.write(float4(0.f),gid);return; }\n"
"    float2 size=float2(prev.get_width(),prev.get_height());\n"
"    float2 uv=(float2(gid)+.5f)/grid,du=1.f/size;\n"
"    float radius=.5f*camera[2].z;\n"
"    float2 r=(uv-.5f)*camera[2].zw;\n"
"    float2 v0=camera[0].xy;\n"
"    float2 vc=v0+similarity(r,camera[1].xy)+cameraLens(r/radius,v0,camera[1].zw,radius);\n"
"    float2 endpoint=r-(1.f-t)*vc;\n"
"    vc=(v0+similarity(endpoint,camera[1].xy)+cameraLens(endpoint/radius,v0,camera[1].zw,radius))*size/camera[2].zw;\n"
"    float bg=camera[0].z>.32f ? fgPatch(prev,curr,uv,du,vc,t):.14f;\n"
"\n"
"    float2 best=0.f;\n"
"    float cost=fgPatch(prev,curr,uv,du,best,t);\n"
"    // Compare each endpoint at this location with the camera prediction\n"
"    // in the OTHER image. A valid background match across a thin object\n"
"    // does not imply both original locations actually belong to that layer.\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float3 a=prev.sample(lin,uv).rgb,b=curr.sample(lin,uv).rgb;\n"
"    float missP=length(a-curr.sample(lin,uv-vc*du).rgb);\n"
"    float missC=length(b-prev.sample(lin,uv+vc*du).rgb);\n"
"    float blocked=min(missP,missC);\n"
"    float contrast=smoothstep(.058f,.185f,blocked);\n"
"    if(bg<.017f && bg+.008f<cost && contrast<.2f){field.write(float4(0.f,0.f,0.f,bg),gid);return;}\n"
"    float stride=clamp(size.y/270.f,2.f,6.f);\n"
"    float2 seed=0.f;\n"
"    for(int pass=0;pass<2 && cost>.008f;pass++){\n"
"        for(int k=0;k<9;k++){\n"
"            if(k==4)continue;\n"
"            float2 v=seed+float2(k%3-1,k/3-1)*stride;\n"
"            float e=fgPatch(prev,curr,uv,du,v,t)+.00038f*length(v);\n"
"            if(e<cost){best=v;cost=e;}\n"
"        }\n"
"        if(pass==0 && cost>.021f && (blocked>.07f || bg>.055f) && (length(vc)>stride*4.5f || camera[0].z<.42f)){\n"
"            for(int k=0;k<16;k++){\n"
"                float2 d=float2(k%4-1.5f,k/4-1.5f);\n"
"                float2 v=d*stride*2.f;\n"
"                if(max(abs(d.x),abs(d.y))<1.f)continue;\n"
"                float e=fgPatch(prev,curr,uv,du,v,t)+.00038f*length(v);\n"
"                if(e<cost){best=v;cost=e;}\n"
"            }\n"
"        }\n"
"        seed=best;\n"
"        stride*=.5f;\n"
"    }\n"
"    // Fast pans can carry the foreground beyond the short search.\n"
"    // Test a wider set only on poorly explained patches. Refine the\n"
"    // winning diagonal or axial motion instead of averaging two layers.\n"
"    // Reserve the reticle footprint plus two coarse cells for the original fit.\n"
"    bool reticle=(options&2u) && all(abs(uv-.5f)*size < size.y*.055f+12.f);\n"
"    if(!reticle && camera[2].y>.78f && camera[3].z>=2.f && length(vc)>24.f &&\n"
"       (bg>.045f || blocked>.115f) && cost>.017f){\n"
"        float priorCost=cost;\n"
"        float2 candidate=best;\n"
"        float low=cost;\n"
"        for(int j=0;j<12;j++){\n"
"            float2 v=float2((j&1)?1:-1,(j/2)%3-1)*float2(j<6?16:22,6);\n"
"            float e=fgPatch(prev,curr,uv,du,v,t,low)+.00034f*length(v);\n"
"            if(e<low){candidate=v;low=e;}\n"
"        }\n"
"        float2 centre=candidate;\n"
"        for(int j=0;j<8;j++){\n"
"            float2 v=centre+float2(j%4<2?((j&1)?1:-1):0,j%4>=2?((j&1)?1:-1):0)*(j<4?2.f:1.f);\n"
"            float e=fgPatch(prev,curr,uv,du,v,t,low)+.00034f*length(v);\n"
"            if(e<low){candidate=v;low=e;}\n"
"            if(j==3)centre=candidate;\n"
"        }\n"
"        if(low<priorCost*.62f && low<.026f && length(candidate-vc)>9.f){\n"
"            // Require agreement over a wider neighbourhood. A camera sample\n"
"            // passing through the same screen location is evidence against it.\n"
"            float2 p=uv+t*candidate*du,q=p-candidate*du;\n"
"            float common=0.f, misses=0.f;\n"
"            for(int j=0;j<5;j++){\n"
"                float2 d=float2(j==0?-1:j==1?1:0,j==2?-1:j==3?1:0)*du*6.f;\n"
"                float3 l=prev.sample(lin,p+d).rgb,r=curr.sample(lin,q+d).rgb;\n"
"                float agree=length(l-r);\n"
"                float forward=length(l-curr.sample(lin,p+d-vc*du).rgb);\n"
"                float reverse=length(r-prev.sample(lin,q+d+vc*du).rgb);\n"
"                common+=1.f-smoothstep(.04f,.11f,agree);\n"
"                misses+=smoothstep(.055f,.14f,min(forward,reverse)-agree);\n"
"            }\n"
"            if(common>3.1f && misses>2.6f){cost=low;best=candidate;}\n"
"        }\n"
"    }\n"
"    float trust=(1.f-smoothstep(.018f,.047f,cost))*smoothstep(-.006f,.018f,max(bg,.075f*contrast)-cost);\n"
"    if(camera[0].z>.50f)trust*=smoothstep(1.0f,3.8f,length(vc-best));\n"
"    field.write(float4(best*trust,trust,bg),gid);\n"
"}\n"
"// Transfer motion, never colour. Re-evaluate the best-supported neighbouring\n"
"// trajectories on a finer grid and reject across colour discontinuities.\n"
"kernel void fg_layer_refine(texture2d<float, access::sample> prev [[texture(0)]],\n"
"                            texture2d<float, access::sample> curr [[texture(1)]],\n"
"                            texture2d<float, access::sample> coarse [[texture(2)]],\n"
"                            texture2d<float, access::write> field [[texture(3)]],\n"
"                            constant float &t [[buffer(0)]],device const float4 *camera [[buffer(1)]],\n"
"                            uint2 gid [[thread_position_in_grid]]){\n"
"    float2 grid=float2(field.get_width(),field.get_height());\n"
"    if(any(float2(gid)>=grid))return;\n"
"    if(camera[2].y<.12f || camera[0].w>.5f || (camera[3].y<.5f && camera[0].z>.72f && camera[2].x<.010f)){field.write(float4(0.f),gid);return;}\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 du=1.f/float2(prev.get_width(),prev.get_height());\n"
"    float2 uv=(float2(gid)+.5f)/grid;\n"
"    float4 local=coarse.sample(lin,uv);\n"
"    float2 best=local.xy/max(.0001f,local.z);\n"
"    float quality=local.z;\n"
"    if(camera[3].y<.5f && quality<.92f && (quality>.01f || local.w>.023f)){\n"
"        float2 flow=0.f;\n"
"        float wt=0.f;\n"
"        float high=0.f;\n"
"        for(int k=0;k<9;k++){\n"
"            float2 d=float2(k%3-1,k/3-1);\n"
"            float4 candidate=coarse.sample(lin,uv+d*du*7.f);\n"
"            float w=candidate.z*candidate.z;\n"
"            wt+=w;flow+=candidate.xy*candidate.z;\n"
"            high=max(high,candidate.z);\n"
"        }\n"
"        if(high>.42f && wt>.48f){\n"
"            flow/=wt;\n"
"            float2 pa=uv+flow*du*t,pb=uv-flow*du*(1.f-t);\n"
"            float3 a=prev.sample(lin,pa).rgb,b=curr.sample(lin,pb).rgb;\n"
"            float e=length(a-b);\n"
"            float support=0.f;\n"
"            for(int k=0;k<4;k++){\n"
"                float2 d=float2(k==0?-1:k==1?1:0,k==2?-1:k==3?1:0)*2.65f*du;\n"
"                float3 err=prev.sample(lin,pa+d).rgb-curr.sample(lin,pb+d).rgb;\n"
"                support+=1.f-smoothstep(.038f,.134f,length(err));\n"
"            }\n"
"            float q=smoothstep(.45f,1.30f,wt)*smoothstep(1.2f,3.2f,support)*(1.f-smoothstep(.060f,.175f,e));\n"
"            if(q>quality){quality=q;best=flow;}\n"
"            else if(e>.22f && quality<.50f)quality*=.3f;\n"
"        }\n"
"    }\n"
"    // On a silhouette the strong gradient is the only reliable component\n"
"    // of velocity. Align that normal, retaining the tangent from the patch.\n"
"    // Scale-induced colour fringes can span more than one output pixel.\n"
"    // The camera grid is half of the source size. Preserve the native fit at 1:1.\n"
"    bool enlarged=float(prev.get_height())>2.f*camera[2].w;\n"
"    if(enlarged && camera[3].z>=3.f && camera[3].y<.5f && local.w>.018f && quality>.018f){\n"
"        float2 p=uv+t*best*du,q=uv-(1.f-t)*best*du;\n"
"        float3 a=prev.sample(lin,p).rgb,b=curr.sample(lin,q).rgb;\n"
"        float2 dx=float2(1.65f*du.x,0.f),dy=float2(0.f,1.65f*du.y);\n"
"        float3 u=prev.sample(lin,p+dx).rgb-prev.sample(lin,p-dx).rgb;\n"
"        float3 v=prev.sample(lin,p+dy).rgb-prev.sample(lin,p-dy).rgb;\n"
"        float3 r=curr.sample(lin,q+dx).rgb-curr.sample(lin,q-dx).rgb;\n"
"        float3 s=curr.sample(lin,q+dy).rgb-curr.sample(lin,q-dy).rgb;\n"
"        // Do not recruit a luma-only background edge from another layer.\n"
"        float3 uc=u-smaa_luma(u),vc=v-smaa_luma(v);\n"
"        float3 rc=r-smaa_luma(r),sc=s-smaa_luma(s);\n"
"        float agree=dot(uc,rc)+dot(vc,sc);\n"
"        if(agree>.004f){\n"
"            float3 gx=mix(r,u,t),gy=mix(s,v,t);\n"
"            float2 projection=float2(dot(b-a,gx),dot(b-a,gy));\n"
"            float2 delta=projection*3.3f/(.006f+dot(gx,gx)+dot(gy,gy));\n"
"            delta*=min(1.f,2.7f/max(length(delta),.001f));\n"
"            float3 aligned=prev.sample(lin,p+du*t*delta).rgb-curr.sample(lin,q-du*(1.f-t)*delta).rgb;\n"
"            float w=smoothstep(.009f,.045f,agree)*smoothstep(.0f,.024f,length(a-b)-length(aligned));\n"
"            best+=w*delta;\n"
"            quality=max(quality,w*.8f*(1.f-smoothstep(.035f,.09f,length(aligned))));\n"
"        }\n"
"    }\n"
"    // Fit the normal velocity of a moving edge from matching RGB\n"
"    // gradients on both sides. Do not recruit the background through a gap.\n"
"    if(camera[3].z>=2.f && camera[3].y<.5f && quality>.14f && local.w>.032f){\n"
"        float2 p=uv+t*best*du,q=uv-(1.f-t)*best*du;\n"
"        float3 a=prev.sample(lin,p).rgb,b=curr.sample(lin,q).rgb;\n"
"        float2 dx=float2(du.x,0.f)*1.25f,dy=float2(0.f,du.y)*1.25f;\n"
"        float3 u=prev.sample(lin,p+dx).rgb-prev.sample(lin,p-dx).rgb;\n"
"        float3 v=prev.sample(lin,p+dy).rgb-prev.sample(lin,p-dy).rgb;\n"
"        float3 r=curr.sample(lin,q+dx).rgb-curr.sample(lin,q-dx).rgb;\n"
"        float3 s=curr.sample(lin,q+dy).rgb-curr.sample(lin,q-dy).rgb;\n"
"        float similarity=(dot(u,r)+dot(v,s))*2.f/(.004f+dot(u,u)+dot(v,v)+dot(r,r)+dot(s,s));\n"
"        if(similarity>.65f){\n"
"            float3 gx=mix(r,u,t),gy=mix(s,v,t);\n"
"            float2 d=float2(dot(b-a,gx),dot(b-a,gy))*2.5f/(.005f+dot(gx,gx)+dot(gy,gy));\n"
"            d*=min(1.f,1.9f/max(length(d),.001f));\n"
"            float3 residual=prev.sample(lin,p+du*t*d).rgb-curr.sample(lin,q-du*(1.f-t)*d).rgb;\n"
"            float w=smoothstep(.65f,.91f,similarity)*smoothstep(.0f,.018f,length(a-b)-length(residual));\n"
"            best+=w*d;\n"
"            quality=max(quality,.82f*w*(1.f-smoothstep(.022f,.075f,length(residual))));\n"
"        }\n"
"    }\n"
"    field.write(float4(best*quality,quality,local.w),gid);\n"
"}\n"
"// The surface has no consumers on cuts or when the camera fit is strong.\n"
"// Keep the producer and warp in lockstep so stale cells are never sampled.\n"
"// Use one continuous trajectory per patch for a dominant camera sweep.\n"
"inline bool lvSweep(device const float4 *camera) {\n"
"    float speed=length(camera[0].xy);\n"
"    // A weak global fit in wide-angle parallax needs\n"
"    // the layer resolver. A pure screen rotation can have zero fastShare.\n"
"    float distortion=length(camera[1].zw)/max(1.f,speed);\n"
"    bool depth=camera[0].z<.55f && distortion>.34f && camera[3].z>=2.f && camera[2].x<.115f;\n"
"    // With a weak global fit, require a fast, coherent perspective turn.\n"
"    // Ordinary translation can instead be an independently moving layer.\n"
"    bool turn=camera[2].y>.86f && distortion>.30f && speed>.035f*camera[2].z;\n"
"    bool sweep=turn || (camera[2].y>.60f && camera[0].z>.48f) ||\n"
"               (speed>.004f*camera[2].z && camera[0].z>.62f);\n"
"    return camera[0].w<.5f && camera[0].z>.355f && camera[3].w<.04f &&\n"
"           camera[2].x<.225f && sweep && !depth && speed>.003f*camera[2].z;\n"
"}\n"
"// Solve inverse projection at the requested presentation time in luma pixels.\n"
"inline float4 lvCameraPath(float2 uv,float t,device const float4 *camera) {\n"
"    float2 size=camera[2].zw,r=(uv-.5f)*size;\n"
"    float2 v=camera[0].xy,lens=camera[1].zw;\n"
"    float radius=.5f*size.x;\n"
"    for(int k=0;k<4;k++){\n"
"        float2 at=r-(1.f-t)*v;\n"
"        v=camera[0].xy+similarity(at,camera[1].xy)+cameraLens(at/radius,camera[0].xy,lens,radius);\n"
"    }\n"
"    float2 n=r/radius;\n"
"    float2 acc=similarity(v,camera[1].xy)+(v*dot(n,lens)+n*dot(v,lens))/radius;\n"
"    float2 change=camera[4].xy+similarity(r,camera[4].zw)+n*dot(n,camera[5].xy);\n"
"    float2 arc=.5f*t*(1.f-t)*(acc-change);\n"
"    return float4(v/size,arc/size);\n"
"}\n"
"inline bool fgSurfaceActive(device const float4 *camera,uint options) {\n"
"    return (!(options&1u) || !lvSweep(camera)) && camera[0].w<=.5f && camera[0].z<.50f;\n"
"}\n"
"// Estimate a shared trajectory on a coarse grid in the output plane.\n"
"// Match both originals symmetrically. A single lucky pixel is not evidence.\n"
"kernel void fg_surface(texture2d<float, access::sample> prev [[texture(0)]],\n"
"                       texture2d<float, access::sample> curr [[texture(1)]],\n"
"                       texture2d<float, access::sample> fwd [[texture(2)]],\n"
"                       texture2d<float, access::sample> bwd [[texture(3)]],\n"
"                       texture2d<float, access::write> field [[texture(7)]],\n"
"                       constant float &t [[buffer(0)]],device const float4 *camera [[buffer(1)]],\n"
"                       constant uint &options [[buffer(2)]],\n"
"                       uint2 gid [[thread_position_in_grid]]){\n"
"    if(gid.x>=field.get_width() || gid.y>=field.get_height())return;\n"
"    if((options&1u) && lvSweep(camera)){\n"
"        constexpr sampler tap(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float2 at=(float2(gid)+.5f)/float2(field.get_width(),field.get_height());\n"
"        float2 du=1.f/float2(prev.get_width(),prev.get_height());\n"
"        float4 path=lvCameraPath(at,t,camera);\n"
"        float2 change=0.f;\n"
"        float loss=0.f;\n"
"        // Symmetric registration, regularised across flat patches. Update\n"
"        // endpoints along the measured normal without changing tangent speed.\n"
"        for(int iter=camera[2].x<.025f?1:0;iter<3;iter++){\n"
"            float r=iter==0?3.5f:iter==1?1.8f:.9f;\n"
"            float2 dx=float2(r,0)*du,dy=float2(0,r)*du;\n"
"            float2 pos=at+path.zw,v=path.xy+change*du;\n"
"            float3 G=float3(.006f,0.f,.006f);\n"
"            float2 rhs=0.f;\n"
"            loss=0.f;\n"
"            for(int j=0;j<5;j++){\n"
"                float2 d=float2(j==0?-1:j==1?1:0,j==2?-1:j==3?1:0)*3.f*du;\n"
"                float2 p=pos+t*v+d,q=p-v;\n"
"                float a=smaa_luma(prev.sample(tap,p).rgb),b=smaa_luma(curr.sample(tap,q).rgb);\n"
"                float e=b-a;\n"
"                loss+=min(.3f,abs(e));\n"
"                float2 g=float2(smaa_luma(prev.sample(tap,p+dx).rgb-prev.sample(tap,p-dx).rgb),\n"
"                                smaa_luma(prev.sample(tap,p+dy).rgb-prev.sample(tap,p-dy).rgb));\n"
"                float2 h=float2(smaa_luma(curr.sample(tap,q+dx).rgb-curr.sample(tap,q-dx).rgb),\n"
"                                smaa_luma(curr.sample(tap,q+dy).rgb-curr.sample(tap,q-dy).rgb));\n"
"                float2 f=mix(h,g,t)*.5f;\n"
"                G+=float3(f.x*f.x,f.x*f.y,f.y*f.y);\n"
"                rhs+=f*e;\n"
"            }\n"
"            float2 shift=float2(G.z*rhs.x-G.y*rhs.y,G.x*rhs.y-G.y*rhs.x)/max(.00001f,G.x*G.z-G.y*G.y);\n"
"            change+=shift*r*min(.90f,1.10f/max(.001f,length(shift)));\n"
"        }\n"
"        field.write(float4(change,loss*.2f,1.f),gid);return;\n"
"    }\n"
"    if(!fgSurfaceActive(camera,options))return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 size=float2(prev.get_width(),prev.get_height()), du=1.f/size;\n"
"    float2 uv=(float2(gid)+.5f)/float2(field.get_width(),field.get_height());\n"
"    float2 scale=size/camera[2].zw;\n"
"    float2 f=fwd.sample(lin,uv).xy*scale, r=-bwd.sample(lin,uv).xy*scale;\n"
"    float2 v=.5f*(f+r);\n"
"    float2 x=fwd.sample(lin,uv-(1.f-t)*v*du).xy*scale;\n"
"    float2 y=-bwd.sample(lin,uv+t*v*du).xy*scale;\n"
"    float2 estimate=.5f*(x+y);\n"
"    float2 sum=estimate;\n"
"    float support=1.f;\n"
"    for(int k=0;k<8;k++){\n"
"        float2 delta=float2(k%2==0?1:-1,k%4<2?1:-1)*.71f;\n"
"        if(k>=4)delta=float2(k==4?1:k==5?-1:0,k==6?1:k==7?-1:0);\n"
"        float2 offset=delta*du*10.f;\n"
"        float2 a=fwd.sample(lin,uv+offset-(1.f-t)*estimate*du).xy*scale;\n"
"        float2 b=-bwd.sample(lin,uv+offset+t*estimate*du).xy*scale;\n"
"        float2 vel=.5f*(a+b);\n"
"        float weight=1.f/(1.f+.10f*dot(a-b,a-b)+.045f*dot(vel-estimate,vel-estimate));\n"
"        support+=weight;\n"
"        sum+=vel*weight;\n"
"    }\n"
"    float2 prior=sum/support;\n"
"    // The prior has zero penalty. Preserve the seed order and strict tie rule.\n"
"    float2 motion=prior;\n"
"    float best=fgPatch(prev,curr,uv,du,prior,t);\n"
"    for(int k=0;k<5;k++){\n"
"        float2 seed=k==0?estimate:k==1?x:k==2?y:k==3?v:float2(0.f);\n"
"        if(length(motion-seed)<.25f)continue;\n"
"        float penalty=.0023f*min(8.f,length(seed-prior));\n"
"        // Patch errors are nonnegative, so this candidate cannot improve best.\n"
"        if(penalty>=best)continue;\n"
"        float cost=fgPatch(prev,curr,uv,du,seed,t,best)+penalty;\n"
"        if(cost<best){best=cost;motion=seed;}\n"
"    }\n"
"    // Robust symmetric least squares on both image gradients. Damp\n"
"    // underconstrained directions, so a straight edge cannot drag a tile.\n"
"    for(int pass=0;pass<2;pass++){\n"
"        float2 p=uv+t*motion*du, q=uv-(1.f-t)*motion*du;\n"
"        float3 mat=float3(.00045f,0.f,.00045f);\n"
"        float2 rhs=0.f;\n"
"        float radius=pass?.90f:1.55f;\n"
"        float2 dx=float2(du.x*radius,0.f),dy=float2(0.f,du.y*radius);\n"
"        for(int k=0;k<9;k++){\n"
"            float2 d=float2(k%3-1,k/3-1)*du*3.f;\n"
"            float e=smaa_luma(curr.sample(lin,q+d).rgb-prev.sample(lin,p+d).rgb);\n"
"            float2 g=float2(smaa_luma(prev.sample(lin,p+d+dx).rgb-prev.sample(lin,p+d-dx).rgb),\n"
"                            smaa_luma(prev.sample(lin,p+d+dy).rgb-prev.sample(lin,p+d-dy).rgb));\n"
"            float2 h=float2(smaa_luma(curr.sample(lin,q+d+dx).rgb-curr.sample(lin,q+d-dx).rgb),\n"
"                            smaa_luma(curr.sample(lin,q+d+dy).rgb-curr.sample(lin,q+d-dy).rgb));\n"
"            g=mix(h,g,t)*(.5f/radius);\n"
"            float wt=1.f/(1.f+70.f*e*e);\n"
"            mat+=wt*float3(g.x*g.x,g.x*g.y,g.y*g.y);\n"
"            rhs+=wt*g*e;\n"
"        }\n"
"        float2 step=float2(mat.z*rhs.x-mat.y*rhs.y,mat.x*rhs.y-mat.y*rhs.x)/max(mat.x*mat.z-mat.y*mat.y,1.e-7f);\n"
"        motion+=step*min(.92f,radius/max(.001f,length(step)));\n"
"    }\n"
"    float2 deviation=motion-prior;\n"
"    float consensus=smoothstep(3.f,7.f,support)*(1.f-smoothstep(1.4f,4.2f,length(deviation)));\n"
"    motion=mix(motion,prior,consensus*.33f);\n"
"    float residual=fgPatch(prev,curr,uv,du,motion,t);\n"
"    if(residual>.044f){\n"
"        float error=residual;\n"
"        float2 candidate=motion;\n"
"        for(int j=0;j<4;j++){\n"
"            float2 d=float2(j==0?-1:j==1?1:0,j==2?-1:j==3?1:0)*du*7.f;\n"
"            float2 z=.5f*(fwd.sample(lin,uv+d).xy-bwd.sample(lin,uv+d).xy)*scale;\n"
"            float dist=length(z-motion);\n"
"            if(dist<.40f || dist>12.f)continue;\n"
"            float penalty=.002f*dist;\n"
"            if(penalty>=error)continue;\n"
"            // Rank with the distance penalty, but confidence uses the raw loss.\n"
"            float loss=fgPatch(prev,curr,uv,du,z,t,error);\n"
"            float cost=loss+penalty;\n"
"            if(cost<error){candidate=z;error=cost;residual=loss;}\n"
"        }\n"
"        motion=candidate;\n"
"    }\n"
"    float confidence=1.f-smoothstep(.050f,.124f,residual);\n"
"    field.write(float4(motion*confidence,confidence,dot(motion,motion)*confidence),gid);\n"
"}\n"
"// A linear sample attenuates detail most at half-pixel offsets. Correct\n"
"// its second moment only along fractional axes. Limit correction to local\n"
"// contrast and to detail shared by the two projections.\n"
"inline float3 fgHigh(texture2d<float, access::sample> tex,float2 u,float3 center,float2 size){\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 f=fract(u*size-.5f);\n"
"    float2 gain=f*(1.f-f);\n"
"    float2 dx=float2(1.f/size.x,0.f),dy=float2(0.f,1.f/size.y);\n"
"    float3 l=tex.sample(lin,u-dx).rgb,r=tex.sample(lin,u+dx).rgb;\n"
"    float3 a=tex.sample(lin,u-dy).rgb,b=tex.sample(lin,u+dy).rgb;\n"
"    float3 lift=gain.x*(center-.5f*(l+r))+gain.y*(center-.5f*(a+b));\n"
"    return clamp(lift,-.044f,.044f);\n"
"}\n"
"inline float3 fgPair(texture2d<float, access::sample> prev,texture2d<float, access::sample> curr,\n"
"                     float2 p,float2 q,float3 a,float3 b,float t,float2 size){\n"
"    float3 base=mix(a,b,t);\n"
"    float support=1.f-smoothstep(.04f,.16f,length(a-b));\n"
"    if(support<=0.f)return base;\n"
"    float3 ha=fgHigh(prev,p,a,size), hb=fgHigh(curr,q,b,size);\n"
"    // When the projected phases differ, favour the better-resolved\n"
"    // endpoint. Only restore high frequencies present with the same sign.\n"
"    float2 pa=fract(p*size-.5f),pb=fract(q*size-.5f);\n"
"    float weight=clamp(t+1.4f*t*(1.f-t)*(dot(pa,1.f-pa)-dot(pb,1.f-pb)),0.f,1.f);\n"
"    float3 detail=mix(ha,hb,weight);\n"
"    float ga=smaa_luma(ha),gb=smaa_luma(hb);\n"
"    float shared=min(abs(ga),abs(gb));\n"
"    float reinforce=smoothstep(.003f,.009f,shared)*(1.f-smoothstep(.012f,.026f,shared))*step(0.f,ga*gb);\n"
"    float agree=1.f-smoothstep(.013f,.04f,length(ha-hb));\n"
"    float3 phase=mix(a,b,weight)-base;\n"
"    float fine=(1.f-smoothstep(.014f,.034f,max(abs(ga),abs(gb))))*smoothstep(3.f,10.f,length((p-q)*size));\n"
"    float3 correction=phase+detail*(.79f+.46f*reinforce+.48f*fine*smoothstep(.001f,.004f,shared)*step(0.f,ga*gb));\n"
"    return clamp(base+correction*support*agree,0.f,1.f);\n"
"}\n"
"inline float3 fgWarp(texture2d<float, access::sample> prevTex,\n"
"                            texture2d<float, access::sample> currTex,\n"
"                            texture2d<float, access::sample> fwdFlow,\n"
"                            texture2d<float, access::sample> bwdFlow,\n"
"                            texture2d<float, access::sample> uiMask,\n"
"                            uint w, uint h, texture2d<float, access::sample> surface,\n"
"                            texture2d<float, access::sample> shortField,\n"
"                             constant float &t, constant uint &options,\n"
"                            device const float4 *camera,\n"
"                            uint2 gid) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 fdims = float2(w, h);\n"
"    float2 invDims = 1.0f / fdims;\n"
"    float2 uv = (float2(gid) + 0.5f) * invDims;\n"
"    float3 cPrev0 = clamp(prevTex.sample(lin, uv).rgb, 0.0f, 1.0f);\n"
"    float3 cCurr0 = clamp(currTex.sample(lin, uv).rgb, 0.0f, 1.0f);\n"
"\n"
"    float2 scale = fdims / float2(fwdFlow.get_width(), fwdFlow.get_height());\n"
"    if (camera[0].w > .5f) { return t < .5f ? cPrev0 : cCurr0; }\n"
"    // Retain narrow static highlights and dark strokes before displaced samples\n"
"    // touch their neighbours. A downsampled HUD mask alone misses 1px lines.\n"
"    float diff0=max(max(abs(cPrev0.r-cCurr0.r),abs(cPrev0.g-cCurr0.g)),abs(cPrev0.b-cCurr0.b));\n"
"    float luma0=smaa_luma(cCurr0);\n"
"    if(diff0<.048f && (luma0>.925f || luma0<.040f)) {\n"
"        return mix(cPrev0,cCurr0,t);\n"
"    }\n"
"    // Preserve static HUD, menus, text, and crosshairs (+ 1.5px fringe) completely untouched.\n"
"    float maxUi = uiMask.sample(lin, uv).r;\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2( 1.5f,  0.0f) * invDims).r);\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2(-1.5f,  0.0f) * invDims).r);\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2( 0.0f,  1.5f) * invDims).r);\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2( 0.0f, -1.5f) * invDims).r);\n"
"    float text=uiMask.sample(lin,uv).g;\n"
"    if(text>.28f && diff0<.15f) {\n"
"        return mix(cPrev0,cCurr0,t);\n"
"    }\n"
"    if(maxUi>.35f && diff0<.09f){\n"
"        if(text>.12f || maxUi>.80f ||\n"
"           fgPatch(prevTex,currTex,uv,invDims,float2(0.f),t)<.036f)return cCurr0;\n"
"    }\n"
"    bool useCamera=options&1u, guardSight=options&2u;\n"
"    if (guardSight && fgStroke(prevTex,currTex,uv,fdims)) {\n"
"        return mix(cPrev0,cCurr0,t);\n"
"    }\n"
"    // A consistent slow RGB patch takes precedence over two distant\n"
"    // background endpoints, even if those endpoints match each other.\n"
"    float4 local=(options&4u)?shortField.sample(lin,uv):float4(0.f);\n"
"    bool turning=(options&4u) && camera[2].y>=.12f;\n"
"    // When the global fit is weak (e.g. parallax), require agreement\n"
"    // between adjacent motion estimates before trusting this surface.\n"
"    // Gradually raise the threshold as the global fit improves.\n"
"    bool useSurface=fgSurfaceActive(camera,options) && (local.z<.30f || camera[0].z<.40f) && text<.20f;\n"
"    float4 sheet=useSurface?surface.sample(lin,uv):float4(0.f);\n"
"    float threshold=.04f+.96f*smoothstep(.43f,.50f,camera[0].z);\n"
"    if(sheet.z>threshold){\n"
"        float2 initial=sheet.xy/sheet.z;\n"
"        float2 gridUV=1.2f/float2(surface.get_width(),surface.get_height());\n"
"        float4 total=sheet*.68f;\n"
"        float2 mean=0.f, xx=0.f, xy=0.f;\n"
"        float3 gram=float3(.35f,0.f,.35f);\n"
"        for(int k=0;k<8;k++){\n"
"            float2 d=float2(k%2==0?1:-1,k%4<2?1:-1);\n"
"            if(k>=4)d=float2(k==4?1:k==5?-1:0,k==6?1:k==7?-1:0);\n"
"            float4 tap=surface.sample(lin,uv+d*gridUV);\n"
"            float2 v=tap.xy/max(.001f,tap.z);\n"
"            float dist=length(initial-v);\n"
"            tap*=(1.f-smoothstep(1.4f,4.6f,dist))*(k<4?.70f:1.f);\n"
"            total+=tap;\n"
"            mean+=tap.z*d;\n"
"            xx+=tap.xy*d.x;\n"
"            xy+=tap.xy*d.y;\n"
"            gram+=tap.z*float3(d.x*d.x,d.x*d.y,d.y*d.y);\n"
"        }\n"
"        float2 path=total.xy/total.z;\n"
"        float spread=max(0.f,total.w/total.z-dot(path,path));\n"
"        gram-=float3(mean.x*mean.x,mean.x*mean.y,mean.y*mean.y)/total.z;\n"
"        float2 slope=float2(gram.z*mean.x-gram.y*mean.y,gram.x*mean.y-gram.y*mean.x)/\n"
"                     max(.12f,gram.x*gram.z-gram.y*gram.y);\n"
"        float2 adjust=((xx-mean.x*path)*slope.x+(xy-mean.y*path)*slope.y)/total.z;\n"
"        path-=adjust*min(.85f,.55f/max(.001f,length(adjust)));\n"
"        float2 p=uv+t*path*invDims,q=uv-(1.f-t)*path*invDims;\n"
"        if(spread<8.f && length(path)<160.f && all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f)){\n"
"            float3 a=prevTex.sample(lin,p).rgb,b=currTex.sample(lin,q).rgb;\n"
"            if(length(a-b)<.39f && max(uiMask.sample(lin,p).g,uiMask.sample(lin,q).g)<.22f &&\n"
"               !(guardSight && (fgStroke(prevTex,currTex,p,fdims)||fgStroke(prevTex,currTex,q,fdims)))){\n"
"                float3 pairRGB=fgPair(prevTex,currTex,p,q,a,b,t,fdims);\n"
"                // Only intervene for partial camera support and a coherent luminance jump.\n"
"                float fit=camera[0].z;\n"
"                float loY=smaa_luma(cPrev0), hiY=smaa_luma(cCurr0);\n"
"                float changeY=hiY-loY;\n"
"                float candidateY=smaa_luma(pairRGB);\n"
"                float excessY=candidateY-clamp(candidateY,min(loY,hiY),max(loY,hiY));\n"
"                if(fit>.04f && fit<.38f && abs(changeY)>.18f && abs(excessY)>.08f){\n"
"                    float direction=sign(excessY);\n"
"                    int votes=0;\n"
"                    for(int j=0;j<4;j++){\n"
"                        float2 off=float2(j==0?-1:j==1?1:0,j==2?-1:j==3?1:0)*3.f*invDims;\n"
"                        float yp=smaa_luma(prevTex.sample(lin,uv+off).rgb);\n"
"                        float yc=smaa_luma(currTex.sample(lin,uv+off).rgb);\n"
"                        float gap=min(direction*(candidateY-yp),direction*(candidateY-yc));\n"
"                        if(sign(changeY)*(yc-yp)>.18f && gap>.04f)votes++;\n"
"                    }\n"
"                    if(votes>=3){\n"
"                        float3 anchorRGB=abs(candidateY-loY)<=abs(candidateY-hiY)?cPrev0:cCurr0;\n"
"                        float3 dRGB=anchorRGB-pairRGB;\n"
"                        float3 sizeRGB=abs(dRGB);\n"
"                        float amount=.5f*smoothstep(.04f,.12f,fit)*(1.f-smoothstep(.21f,.38f,fit))\n"
"                                    *smoothstep(.18f,.32f,abs(changeY))*smoothstep(.08f,.20f,abs(excessY));\n"
"                        float peak=max(sizeRGB.r,max(sizeRGB.g,sizeRGB.b));\n"
"                        pairRGB+=dRGB*min(amount,(16.f/255.f)/max(.0001f,peak));\n"
"                    }\n"
"                }\n"
"                return pairRGB;\n"
"            }\n"
"        }\n"
"    }\n"
"    float2 slow=local.xy/max(local.z,.0001f);\n"
"    float3 lp=cPrev0,lc=cCurr0;\n"
"    float stable=0.f;\n"
"    if(turning && (local.w>.021f || local.z>.15f)){\n"
"        // Extend motion into the narrow rim where a patch straddles both layers.\n"
"        // Choose by agreement of the *pixel* in both originals, never dilate colour.\n"
"        float2 du=6.f*invDims;\n"
"        for(int k=0;k<5;k++){\n"
"            if(k && (stable>.80f || (local.z<.02f && diff0>.19f)))break;\n"
"            float2 d=k==1?float2(du.x,0.f):k==2?float2(-du.x,0.f):k==3?float2(0.f,du.y):float2(0.f,-du.y);\n"
"            float4 candidate=k?shortField.sample(lin,uv+d):local;\n"
"            if(candidate.z<.14f)continue;\n"
"            float2 v=candidate.xy/candidate.z;\n"
"            float3 a=prevTex.sample(lin,uv+t*v*invDims).rgb;\n"
"            float3 b=currTex.sample(lin,uv-(1.f-t)*v*invDims).rgb;\n"
"            float quality=smoothstep(.12f,.72f,candidate.z)*(1.f-smoothstep(.048f,.18f,length(a-b)));\n"
"            if(quality>stable){lp=a;lc=b;slow=v;stable=quality;}\n"
"        }\n"
"    }\n"
"    if(turning && camera[3].z>=2.f && stable>.19f && local.z>.15f && local.w>.023f){\n"
"        float2 d=slow*invDims;\n"
"        float2 p=uv+t*d, q=uv-(1.f-t)*d;\n"
"        float3 a=prevTex.sample(lin,p).rgb,b=currTex.sample(lin,q).rgb;\n"
"        float2 dx=float2(invDims.x,0.f)*1.5f,dy=float2(0.f,invDims.y)*1.5f;\n"
"        float3 x=prevTex.sample(lin,p+dx).rgb-prevTex.sample(lin,p-dx).rgb;\n"
"        float3 y=prevTex.sample(lin,p+dy).rgb-prevTex.sample(lin,p-dy).rgb;\n"
"        float3 u=currTex.sample(lin,q+dx).rgb-currTex.sample(lin,q-dx).rgb;\n"
"        float3 v=currTex.sample(lin,q+dy).rgb-currTex.sample(lin,q-dy).rgb;\n"
"        float match=2.f*(dot(x,u)+dot(y,v))/(.006f+dot(x,x)+dot(y,y)+dot(u,u)+dot(v,v));\n"
"        if(match>.66f){\n"
"            float3 gx=mix(u,x,t),gy=mix(v,y,t);\n"
"            float2 delta=float2(dot(b-a,gx),dot(b-a,gy))*3.f/(.005f+dot(gx,gx)+dot(gy,gy));\n"
"            delta*=min(1.f,1.65f/max(length(delta),.001f));\n"
"            float2 newP=p+t*delta*invDims,newQ=q-(1.f-t)*delta*invDims;\n"
"            float3 l=prevTex.sample(lin,newP).rgb,r=currTex.sample(lin,newQ).rgb;\n"
"            if(length(l-r)<min(.068f,length(a-b)+.002f)){\n"
"                float w=smoothstep(.66f,.92f,match);\n"
"                lp=mix(a,l,w);lc=mix(b,r,w);slow+=delta*w;stable=max(stable,w*.82f);\n"
"            }\n"
"        }\n"
"    }\n"
"    // A close local patch is stronger evidence than matching distant\n"
"    // endpoints behind an occluder. Never feed an interpolated result back.\n"
"    if(turning && stable>.37f && local.z>.22f) return mix(lp,lc,t);\n"
"    // Evaluate the model at the current endpoint of this trajectory.\n"
"    float2 cam=0.f, bend=0.f;\n"
"    float score=useCamera?camera[0].z:0.f;\n"
"    bool layered=score<.45f || camera[2].x>.018f;\n"
"    float2 coeff=camera[1].xy;\n"
"    if(score>.17f){\n"
"        float2 centered=(uv-.5f)*fdims/scale;\n"
"        float2 n=centered*(2.f*scale.x/fdims.x);\n"
"        float2 base=camera[0].xy;\n"
"        float2 curve=camera[1].zw;\n"
"        float radius=.5f*fdims.x/scale.x;\n"
"        float2 shift=base+similarity(centered,coeff)+cameraLens(n,base,curve,radius);\n"
"        for(int iter=0;iter<3;iter++){\n"
"            float2 anchor=centered-(1.f-t)*shift;\n"
"            shift=base+similarity(anchor,coeff)+cameraLens(anchor/radius,base,curve,radius);\n"
"        }\n"
"        cam=shift*scale;\n"
"        // Correct the midpoint of a curved path. Approximate the arc\n"
"        // through its acceleration at the output pixel (zero for a pan).\n"
"        float2 vel=cam/scale;\n"
"        float2 acc=similarity(vel,coeff)+(vel*dot(n,camera[1].zw)+n*dot(vel,camera[1].zw))*(2.f*scale.x/fdims.x);\n"
"        // Spatial curvature and time-varying velocity are different terms.\n"
"        // Correct both before testing projected colours for occlusion.\n"
"        float2 change=camera[4].xy+similarity(centered,camera[4].zw)+n*dot(n,camera[5].xy);\n"
"        float2 arc=.5f*t*(1.f-t)*(acc-change)*scale;\n"
"        bend=arc;\n"
"        if(length(cam)>0.5f && length(cam)<200.f){\n"
"            float2 p=uv+(arc+t*cam)*invDims, q=uv+(arc-(1.f-t)*cam)*invDims;\n"
"            float3 a=prevTex.sample(lin,p).rgb,b=currTex.sample(lin,q).rgb;\n"
"            float e=length(a-b), diff=length(cPrev0-cCurr0);\n"
"            // At a viewport boundary only one endpoint is observable.\n"
"            // Never compare a real projection to clamp-to-edge replicas.\n"
"            bool validP=all(p>=0.f)&&all(p<=1.f), validQ=all(q>=0.f)&&all(q<=1.f);\n"
"            if(validP!=validQ && score>.42f && stable<.30f && local.z<.24f && maxUi<.32f && text<.18f){\n"
"                float2 visible=validP?p:q;\n"
"                if(uiMask.sample(lin,visible).g<.22f && !(guardSight && fgStroke(prevTex,currTex,visible,fdims))){\n"
"                    return validP?a:b;\n"
"                }\n"
"            }\n"
"            if(turning){\n"
"                // Validate layer ownership at both projected endpoints.\n"
"                float2 offset=slow*invDims;\n"
"                float4 originP=shortField.sample(lin,p),originQ=shortField.sample(lin,q);\n"
"                float2 vp=originP.z>.10f ? originP.xy/originP.z*invDims : offset;\n"
"                float2 vq=originQ.z>.10f ? originQ.xy/originQ.z*invDims : offset;\n"
"                float2 occ=float2(shortField.sample(lin,p-t*vp).z,shortField.sample(lin,q+(1.f-t)*vq).z);\n"
"                // One projected endpoint can hit the moving silhouette.\n"
"                // Compare against a nearby high-confidence interior in chroma.\n"
"                float3 abEdge=a-b;\n"
"                if(fdims.y>2.f*camera[2].w && camera[3].z>=3.f && camera[3].y<.5f && length(cam)>9.f &&\n"
"                   length(abEdge-smaa_luma(abEdge))>.077f && e>.076f && local.z<.49f && score>.38f &&\n"
"                   all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f)){\n"
"                    float2 seed=uv;\n"
"                    float high=0.f;\n"
"                    for(int k=0;k<8;k++){\n"
"                        float2 d=float2(k%2==0?1:-1,k%4<2?1:-1);\n"
"                        if(k>=4)d=float2(k==4?1:k==5?-1:0,k==6?1:k==7?-1:0);\n"
"                        float2 tap=uv+d*invDims*9.f;\n"
"                        float w=shortField.sample(lin,tap).z;\n"
"                        if(w>high){high=w;seed=tap;}\n"
"                    }\n"
"                    if(high>.56f){\n"
"                        float3 fg=mix(prevTex.sample(lin,seed).rgb,currTex.sample(lin,seed).rgb,t);\n"
"                        float3 ac=a-fg,bc=b-fg;\n"
"                        float da=length(ac-smaa_luma(ac)),db=length(bc-smaa_luma(bc));\n"
"                        float3 u=cPrev0-fg,v=cCurr0-fg;\n"
"                        float dc=min(length(u-smaa_luma(u)),length(v-smaa_luma(v)));\n"
"                        if(dc>.080f && min(da,db)<.098f && max(da,db)>.135f && abs(da-db)>.077f){\n"
"                            return da>db?a:b;\n"
"                        }\n"
"                    }\n"
"                }\n"
"                // A background gap can be hidden behind different parts of the\n"
"                // foreground in BOTH source frames. Even a perfect match at p,q\n"
"                // is invalid then. Check endpoint ownership independently.\n"
"                if(camera[3].y<.5f && max(occ.x,occ.y)>.25f && local.z<.60f){\n"
"                    float3 anchor=mix(cPrev0,cCurr0,t);\n"
"                    float3 dA=a-anchor,dB=b-anchor;\n"
"                    float3 vary=cPrev0-cCurr0;\n"
"                    float tol=.072f+.55f*length(vary-smaa_luma(vary));\n"
"                    float da=length(dA-.90f*smaa_luma(dA));\n"
"                    float db=length(dB-.90f*smaa_luma(dB));\n"
"                    if(min(da,db)>tol && min(occ.x,occ.y)>.15f){\n"
"                        return stable>.35f?mix(lp,lc,t):anchor;\n"
"                    }\n"
"                    if(occ.x>.62f && occ.y<.18f && da>db+.014f && all(q>=0.f)&&all(q<=1.f))return b;\n"
"                    if(occ.y>.62f && occ.x<.18f && db>da+.014f && all(p>=0.f)&&all(p<=1.f))return a;\n"
"                }\n"
"                bool reliable=score>.38f && length(cam)>10.f;\n"
"                if(stable>.48f && (!reliable || e>.077f || local.z>.38f || max(occ.x,occ.y)>.45f)){\n"
"                    return mix(lp,lc,t);\n"
"                }\n"
"                if(reliable && e>.065f && local.w<.047f && max(occ.x,occ.y)<.2f &&\n"
"                   all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f)){\n"
"                    return fgPair(prevTex,currTex,p,q,a,b,t,fdims);\n"
"                }\n"
"                if(reliable && e>.045f && max(occ.x,occ.y)>.14f && local.z<.42f && all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f)){\n"
"                    // Score visible sides using colour relative to the local unwarped\n"
"                    // neighbourhood. This also handles narrow gaps hidden at both ends.\n"
"                    float3 anchor=mix(cPrev0,cCurr0,t);\n"
"                    float3 da=a-anchor,db=b-anchor;\n"
"                    float ea=length(da-.83f*smaa_luma(da))+.095f*occ.x;\n"
"                    float eb=length(db-.83f*smaa_luma(db))+.095f*occ.y;\n"
"                    if(min(ea,eb)>.12f && diff0<.26f){\n"
"                        return anchor;\n"
"                    }\n"
"                    if(abs(ea-eb)>.036f){\n"
"                        return ea<eb?a:b;\n"
"                    }\n"
"                }\n"
"            }\n"
"            if(score>.32f && e>.065f){\n"
"                bool inkA=uiMask.sample(lin,p).g>.24f, inkB=uiMask.sample(lin,q).g>.24f;\n"
"                if(inkA || inkB) {\n"
"                    float3 rgb=inkA && inkB?mix(cPrev0,cCurr0,t):(inkA?b:a);\n"
"                    return rgb;\n"
"                }\n"
"            }\n"
"            if (guardSight && score>.32f) {\n"
"                bool blockedP=fgStroke(prevTex,currTex,p,fdims);\n"
"                bool blockedQ=fgStroke(prevTex,currTex,q,fdims);\n"
"                if(blockedP || blockedQ){\n"
"                    float3 visible=blockedP && blockedQ?mix(cPrev0,cCurr0,t):(blockedP?b:a);\n"
"                    return visible;\n"
"                }\n"
"            }\n"
"            // A cleared short-motion field is not evidence for a perfect match.\n"
"            // Check both projected velocities before extending the global warp.\n"
"            if(score>.42f && camera[3].y<.5f && local.z<.14f && stable<.22f && maxUi<.3f && text<.19f &&\n"
"               all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f)){\n"
"                float2 f=fwdFlow.sample(lin,q).xy*scale, r=-bwdFlow.sample(lin,p).xy*scale;\n"
"                float radius=2.2f+.045f*length(cam);\n"
"                bool consistent=max(length(f-cam),length(r-cam))<radius && (turning || e<.11f);\n"
"                bool background=turning && local.w>.0001f && local.w<.057f && score>.53f && e<.23f;\n"
"                if(consistent || background)return fgPair(prevTex,currTex,p,q,a,b,t,fdims);\n"
"            }\n"
"            if(camera[3].y<.5f && score>.72f && camera[2].x<.010f && e<.25f && length(cam)>1.f &&\n"
"               all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f))return fgPair(prevTex,currTex,p,q,a,b,t,fdims);\n"
"            if(score>.41f && text<.19f && maxUi<.3f && local.z<.24f && stable<.30f &&\n"
"               all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f) && length(cam)>1.5f){\n"
"                if(e<.045f && diff>.050f && local.z<.11f)return fgPair(prevTex,currTex,p,q,a,b,t,fdims);\n"
"                float prior=fgPatch(prevTex,currTex,uv+arc*invDims,invDims,cam,t);\n"
"                float staticCost=prior<.084f?fgPatch(prevTex,currTex,uv,invDims,float2(0.f),t):0.f;\n"
"                if(prior<.084f && prior+.007f<staticCost && e<.33f){\n"
"                    return fgPair(prevTex,currTex,p,q,a,b,t,fdims);\n"
"                }\n"
"            }\n"
"            if(diff<.025f && e>.12f && maxUi>.15f) {\n"
"                return mix(cPrev0,cCurr0,t);\n"
"            }\n"
"            if(score>.32f && e<.065f && (diff>.035f || e<.023f)\n"
"               && all(p>=0.f) && all(q>=0.f) && all(p<=1.f) && all(q<=1.f)){\n"
"                float3 shifted=fgPair(prevTex,currTex,p,q,a,b,t,fdims);\n"
"                if ((!turning || local.w>.060f) && layered && diff0<.19f && abs(smaa_luma(shifted-cCurr0))>.21f){\n"
"                    float2 f=fwdFlow.sample(lin,uv).xy*scale;\n"
"                    float2 bwd=bwdFlow.sample(lin,uv).xy*scale;\n"
"                    if (min(length(f-cam),length(bwd+cam))>2.f)\n"
"                        shifted=fgGuard(prevTex,currTex,uv,invDims*1.6f,cPrev0,cCurr0,shifted);\n"
"                }\n"
"                return shifted;\n"
"            }\n"
"        }\n"
"    }\n"
"    if(stable>.50f){\n"
"        return mix(lp,lc,t);\n"
"    }\n"
"    float2 fwd0 = fwdFlow.sample(lin, uv).xy * scale;\n"
"    float2 bwd0 = bwdFlow.sample(lin, uv).xy * scale;\n"
"    float fLen = length(fwd0);\n"
"    float bLen = length(bwd0);\n"
"    if (fLen < 0.35f && bLen < 0.35f) {\n"
"        return mix(cPrev0,cCurr0,t);\n"
"    }\n"
"    if (fLen > 160.0f) fwd0 *= (160.0f / fLen);\n"
"    if (bLen > 160.0f) bwd0 *= (160.0f / bLen);\n"
"\n"
"    float2 pos = float2(gid) + 0.5f;\n"
"    if (!turning && layered && score<.62f && length(fwd0+bwd0)>2.f && diff0<.095f) {\n"
"        float2 delta=2.f*invDims;\n"
"        float3 x=prevTex.sample(lin,uv+delta).rgb;\n"
"        float3 y=currTex.sample(lin,uv-delta).rgb;\n"
"        if(length(x-cPrev0)+length(y-cCurr0)<.24f) {\n"
"            return mix(cPrev0,cCurr0,t);\n"
"        }\n"
"    }\n"
"    float2 v0 = 0.5f * (fwd0 - bwd0);\n"
"    float2 v1 = fwd0;\n"
"    float2 v2 = -bwd0;\n"
"    float2 v3 = fwdFlow.sample(lin, (pos - (1.f-t) * fwd0) * invDims).xy * scale;\n"
"    float v3Len = length(v3);\n"
"    if (v3Len > 160.0f) v3 *= (160.0f / v3Len);\n"
"    float2 v4 = -bwdFlow.sample(lin, (pos - t * bwd0) * invDims).xy * scale;\n"
"    float v4Len = length(v4);\n"
"    if (v4Len > 160.0f) v4 *= (160.0f / v4Len);\n"
"\n"
"    float2 cands[6] = {v0,v1,v2,v3,v4,cam};\n"
"    int candidates = score>.17f && length(cam)>.5f ? 6 : 5;\n"
"    float3 bestP = cPrev0, bestC = cCurr0;\n"
"    float2 bestV = v0;\n"
"    float2 bestOrigin=pos;\n"
"    float bestErr = 1e9f;\n"
"    float2 bias=cam*smoothstep(.15f,.60f,score);\n"
"    for (int i = 0; i < candidates; i++) {\n"
"        float2 vi = cands[i];\n"
"        if(i>0 && all(abs(vi-bestV)<.012f))continue;\n"
"        float2 origin=i==5?pos+bend:pos;\n"
"        float3 pI = clamp(prevTex.sample(lin, (origin + t * vi) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 cI = clamp(currTex.sample(lin, (origin - (1.f-t) * vi) * invDims).rgb, 0.0f, 1.0f);\n"
"        float err = length(pI - cI) + .0012f * length(vi - bias);\n"
"        if (err < bestErr) {\n"
"            bestErr = err;\n"
"            bestP = pI;\n"
"            bestC = cI;\n"
"            bestV = vi;\n"
"            bestOrigin=origin;\n"
"        }\n"
"    }\n"
"\n"
"    float2 alignedF=fwdFlow.sample(lin,(bestOrigin-(1.f-t)*bestV)*invDims).xy*scale;\n"
"    float2 alignedB=bwdFlow.sample(lin,(bestOrigin+t*bestV)*invDims).xy*scale;\n"
"    bool pan=score>.38f && length(cam)>1.f;\n"
"    float alignedErr=length(alignedF+alignedB);\n"
"    float support=1.f-smoothstep(1.5f,4.f,max(length(alignedF-bestV),length(alignedB+bestV)));\n"
"    float fbErr=pan?mix(length(fwd0+bwd0),alignedErr,support):alignedErr;\n"
"    float matchTrust = (1.0f - smoothstep(0.08f, 0.24f, bestErr)) * (1.0f - smoothstep(3.0f, 8.0f, fbErr));\n"
"    float3 matchedRgb = mix(bestP, bestC, t);\n"
"    float2 pPos = bestOrigin + t * bestV;\n"
"    float2 cPos = bestOrigin - (1.f-t) * bestV;\n"
"    bool prevOob = (pPos.x < 0.0f || pPos.y < 0.0f || pPos.x > fdims.x || pPos.y > fdims.y);\n"
"    bool currOob = (cPos.x < 0.0f || cPos.y < 0.0f || cPos.x > fdims.x || cPos.y > fdims.y);\n"
"    if (prevOob && !currOob) { matchedRgb = bestC; matchTrust = 1.0f; }\n"
"    else if (currOob && !prevOob) { matchedRgb = bestP; matchTrust = 1.0f; }\n"
"    else if (prevOob && currOob) { matchedRgb = cCurr0; matchTrust = 0.0f; }\n"
"\n"
"    // Prefer the visible endpoint whose projected motion agrees with the match.\n"
"    float errC=length(alignedF-bestV), errP=length(alignedB+bestV);\n"
"    bool useCurrSide = pan ? (fLen<=bLen) : errC+.4f < errP || (abs(errP-errC)<=.4f && t>=.5f);\n"
"    float2 vBg = useCurrSide ? fwd0 : -bwd0;\n"
"    float3 disoccRgb = useCurrSide\n"
"        ? clamp(currTex.sample(lin, (pos - (1.f-t) * vBg) * invDims).rgb, 0.0f, 1.0f)\n"
"        : clamp(prevTex.sample(lin, (pos + t * vBg) * invDims).rgb, 0.0f, 1.0f);\n"
"    float3 axis=cCurr0-cPrev0;\n"
"    float gap=dot(axis,axis);\n"
"    if(layered && (bestErr>.080f || fbErr>4.f) && abs(smaa_luma(axis))>.29f && text<.10f && length(fwd0+bwd0)>2.f) {\n"
"        float2 stepUV=invDims*clamp(fdims.y*.0055f,3.f,10.f);\n"
"        float2 coverage=0.f;\n"
"        float3 midColor=.5f*(cPrev0+cCurr0);\n"
"        float3 normal=axis/max(gap,.0001f);\n"
"        for(int i=0;i<8;i++){\n"
"            float2 d=float2(i<3?-1.f:(i>=5?1.f:0.f),i<3?i-1:(i>=5?i-6:(i==3?-1:1)));\n"
"            float2 p=uv+d*stepUV;\n"
"            float2 projected=float2(dot(prevTex.sample(lin,p).rgb-midColor,normal),dot(currTex.sample(lin,p).rgb-midColor,normal));\n"
"            coverage+=clamp(.5f+projected*1.65f,0.f,1.f);\n"
"        }\n"
"        coverage*=.125f;\n"
"        float total=mix(coverage.x,coverage.y,t);\n"
"        if(coverage.y-coverage.x>.12f && abs(total-.5f)>.068f && max(coverage.y,1.f-coverage.x)>.84f){\n"
"            return total>.5f?cCurr0:cPrev0;\n"
"        }\n"
"    }\n"
"    float3 outRgb=mix(disoccRgb,matchedRgb,matchTrust);\n"
"    float2 bgPos=pos+(useCurrSide?t-1.f:t)*vBg;\n"
"    bool badBg=guardSight && matchTrust<.999f && fgStroke(prevTex,currTex,bgPos*invDims,fdims);\n"
"    bool badP=guardSight && fgStroke(prevTex,currTex,pPos*invDims,fdims);\n"
"    bool badC=guardSight && fgStroke(prevTex,currTex,cPos*invDims,fdims);\n"
"    badP=badP || (bestErr>.06f && uiMask.sample(lin,pPos*invDims).g>.24f);\n"
"    badC=badC || (bestErr>.06f && uiMask.sample(lin,cPos*invDims).g>.24f);\n"
"    badBg=badBg || (matchTrust<.99f && uiMask.sample(lin,bgPos*invDims).g>.24f);\n"
"    if(badP || badC || badBg){\n"
"        float3 clean=badP && badC?mix(cPrev0,cCurr0,t):(badP?bestC:(badC?bestP:matchedRgb));\n"
"        return clean;\n"
"    }\n"
"    if(!pan && !prevOob && !currOob) {\n"
"        float diff=length(cPrev0-cCurr0);\n"
"        float useWarp=smoothstep(.02f,.10f,diff)*(1.f-smoothstep(.07f,.19f,bestErr))*(1.f-smoothstep(2.f,6.f,fbErr));\n"
"        float coherence=(1.f-smoothstep(.35f,1.8f,length(fwd0+bwd0)))*smoothstep(1.f,3.f,fLen);\n"
"        float3 fallback=mix(cPrev0,cCurr0,t);\n"
"        if (fbErr>5.f && diff>.30f && abs(errC-errP)>2.f) fallback=disoccRgb;\n"
"        outRgb=mix(fallback,outRgb,max(useWarp,coherence));\n"
"    }\n"
"\n"
"    // Port of Veyra VfgAmdFinalMerge.hlsl Outer-Border Soft Envelope Guard\n"
"    uint distX = min(gid.x, w - 1u - gid.x);\n"
"    uint distY = min(gid.y, h - 1u - gid.y);\n"
"    uint marginX = min(max(48u, w / 32u), w / 6u);\n"
"    uint marginY = min(max(48u, h / 20u), h / 6u);\n"
"    if (distX < marginX || distY < marginY) {\n"
"        float rOff = float(clamp(int(min(w, h) / 360u), 2, 6));\n"
"        float3 pL = clamp(prevTex.sample(lin, uv + float2(-rOff, 0.0f) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 pR = clamp(prevTex.sample(lin, uv + float2( rOff, 0.0f) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 pU = clamp(prevTex.sample(lin, uv + float2(0.0f, -rOff) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 pD = clamp(prevTex.sample(lin, uv + float2(0.0f,  rOff) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 qL = clamp(currTex.sample(lin, uv + float2(-rOff, 0.0f) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 qR = clamp(currTex.sample(lin, uv + float2( rOff, 0.0f) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 qU = clamp(currTex.sample(lin, uv + float2(0.0f, -rOff) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 qD = clamp(currTex.sample(lin, uv + float2(0.0f,  rOff) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 envMin = min(min(min(cPrev0, cCurr0), min(pL, pR)), min(min(pU, pD), min(min(qL, qR), min(qU, qD))));\n"
"        float3 envMax = max(max(max(cPrev0, cCurr0), max(pL, pR)), max(max(pU, pD), max(max(qL, qR), max(qU, qD))));\n"
"        float edgeProx = max(1.0f - smoothstep(float(marginX) * 0.65f, float(marginX), float(distX)),\n"
"                             1.0f - smoothstep(float(marginY) * 0.65f, float(marginY), float(distY)));\n"
"        float borderW = edgeProx * max(1.0f - matchTrust, smoothstep(1.5f, 4.5f, fbErr));\n"
"        outRgb = mix(outRgb, clamp(outRgb, envMin - (1.5f / 255.0f), envMax + (1.5f / 255.0f)), borderW);\n"
"    }\n"
"    if ((!turning || local.w>.060f) && layered && (matchTrust<.93f || length(fwd0+bwd0)>2.f)) outRgb=fgGuard(prevTex,currTex,uv,invDims*2.f,cPrev0,cCurr0,outRgb);\n"
"    return clamp(outRgb, 0.0f, 1.0f);}\n"
"\n"
"// Restore the slope of a sampled edge, never extend the local luma range.\n"
"// Apply to each insert. No generated texture feeds the history.\n"
"kernel void fg_recover_edges(texture2d<half, access::read> src [[texture(0)]],\n"
"                             texture2d<half, access::write> dst [[texture(1)]],\n"
"                             texture2d<float, access::sample> ui [[texture(2)]],\n"
"                             device const float4 *camera [[buffer(0)]],\n"
"                             uint2 gid [[thread_position_in_grid]]) {\n"
"    uint2 size=uint2(src.get_width(),src.get_height());\n"
"    if(any(gid>=size))return;\n"
"    half4 c=src.read(gid);\n"
"    if(camera[0].w>.5f || camera[3].y>.5f || any(gid==0u) || any(gid+1u>=size)){dst.write(c,gid);return;}\n"
"    const half3 y=half3(.2126h,.7152h,.0722h);\n"
"    half l=dot(src.read(gid-uint2(1,0)).rgb,y), r=dot(src.read(gid+uint2(1,0)).rgb,y);\n"
"    half u=dot(src.read(gid-uint2(0,1)).rgb,y), d=dot(src.read(gid+uint2(0,1)).rgb,y);\n"
"    bool horizontal=abs(r-l)>=abs(d-u);\n"
"    half a=horizontal?l:u, b=horizontal?r:d;\n"
"    half lum=dot(c.rgb,y);\n"
"    half gain=.154h*saturate((abs(b-a)-.047h)*10.625h);\n"
"    if(gain>0.h){\n"
"        constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float2 mask=ui.sample(lin,(float2(gid)+.5f)/float2(size)).rg;\n"
"        half offset=clamp(gain*(lum-.5h*(a+b)),min(0.h,min(a,b)-lum),max(0.h,max(a,b)-lum));\n"
"        half coverage=1.h-half(smoothstep(.04f,.30f,max(mask.x,mask.y)));\n"
"        c.rgb=saturate(c.rgb+coverage*clamp(offset,-.022h,.022h));\n"
"    }\n"
"    // Texture loses modulation at fractional shifts. Limit the lift on\n"
"    // isolated peaks and skip high-contrast edges and stable overlays.\n"
"    half lo=min(min(l,r),min(u,d)),hi=max(max(l,r),max(u,d));\n"
"    half range=hi-lo;\n"
"    if(range>.012h && range<.31h && camera[2].y>.10f && camera[3].x<2.f){\n"
"        constexpr sampler tap(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float2 mask=ui.sample(tap,(float2(gid)+.5f)/float2(size)).rg;\n"
"        half band=smoothstep(.012h,.06h,range)*(1.h-smoothstep(.115h,.24h,range));\n"
"        half residual=lum-(l+r+u+d)*.25h;\n"
"        half activity=min(abs(l-lum)+abs(r-lum),abs(u-lum)+abs(d-lum));\n"
"        half coverage=smoothstep(.002h,.026h,activity);\n"
"        // Restore more contrast in low-amplitude grain. In a strong\n"
"        // gradient, a larger gain would accentuate phase errors.\n"
"        half gainFine=.27h+.22h*(1.h-smoothstep(.042h,.14h,range));\n"
"        half lift=clamp(residual*gainFine,-.014h,.014h)*coverage;\n"
"        half weight=band*half(1.f-smoothstep(.012f,.12f,max(mask.x,mask.y)));\n"
"        c.rgb=saturate(c.rgb+weight*lift);\n"
"    }\n"
"    dst.write(c,gid);\n"
"}\n"
"// Match stationary ridges at two spatial scales. Permit a changing\n"
"// background under translucent ink while requiring a shared polarity.\n"
"// Match screen-space edges, including broad translucent strokes and shadows.\n"
"// A fixed patch must have structure in BOTH images. Flat sky is not a HUD.\n"
"inline float fgFixedPatch(texture2d<float, access::sample> prev, texture2d<float, access::sample> curr,\n"
"                          float2 p,float2 dims){\n"
"    if(any(abs(p-.5f)*dims>dims.y*.048f))return 0.f;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 center=float2(smaa_luma(prev.sample(lin,p).rgb),smaa_luma(curr.sample(lin,p).rgb));\n"
"    float diff=abs(center.x-center.y);\n"
"    if(diff>.065f)return 0.f;\n"
"    float peak=0.f;\n"
"    for(int i=0;i<8;i++){\n"
"        float2 offset=float2((i==0||i==4)?1:(i==1||i==5)?-1:0,(i==2||i==6)?1:(i==3||i==7)?-1:0);\n"
"        float2 a=p+offset*(i<4?3.f:7.f)/dims;\n"
"        float2 d=float2(smaa_luma(prev.sample(lin,a).rgb),smaa_luma(curr.sample(lin,a).rgb))-center;\n"
"        if(d.x*d.y>0.f)peak=max(peak,min(abs(d.x),abs(d.y))-.9f*abs(d.x-d.y));\n"
"    }\n"
"    return smoothstep(.030f,.080f,peak)*(1.f-smoothstep(.010f,.042f,diff));\n"
"}\n"
"inline float fgInk(texture2d<float, access::sample> prev, texture2d<float, access::sample> curr,\n"
"                   float2 p, float2 dims) {\n"
"    if(any(abs(p-.5f)*dims>dims.y*.046f))return 0.f;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float a=smaa_luma(prev.sample(lin,p).rgb), b=smaa_luma(curr.sample(lin,p).rgb);\n"
"    float strength=0.f;\n"
"    for(int k=0;k<2;k++){\n"
"        float2 delta=max(1.6f,dims.y*(k?.0042f:.002f))/dims;\n"
"        float2 x=fgRidge(prev,p,delta,a), y=fgRidge(curr,p,delta,b);\n"
"        float2 pair=select(float2(0.f),min(abs(x),abs(y)),x*y>0.f);\n"
"        strength=max(strength,max(pair.x,pair.y));\n"
"    }\n"
"    return smoothstep(.060f,.175f,strength-.22f*abs(a-b));\n"
"}\n"
"// A screen-colour agreement alone cannot distinguish a foreground from a\n"
"// background gap. Check the visibility of both screen samples under the full\n"
"// camera motion. A genuine moving line should have visible surroundings.\n"
"inline float lvMaterial(float3 delta) {\n"
"    return length(delta-smaa_luma(delta));\n"
"}\n"
"inline bool lvOccluded(texture2d<float, access::sample> prev,\n"
"                       texture2d<float, access::sample> curr,\n"
"                       float2 uv,float2 motion,float3 c,float3 d,float3 projected) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float span=lvMaterial(c-d);\n"
"    float error=lvMaterial(projected-.5f*(c+d));\n"
"    if(span>.11f || error<.065f+.60f*span)return false;\n"
"    float3 fromPrev=curr.sample(lin,uv-motion).rgb;\n"
"    float3 fromCurr=prev.sample(lin,uv+motion).rgb;\n"
"    return min(lvMaterial(fromPrev-c),lvMaterial(fromCurr-d))>.065f;\n"
"}\n"
"// The two endpoints of a camera trajectory may agree even when they are\n"
"// both behind the same moving object. Test the reverse correspondence at\n"
"// the observed surface, including luma when the two materials have similar\n"
"// chroma. Neighbouring patches can lend velocity but never their colour.\n"
"inline float3 lvVisibleSurface(texture2d<float, access::sample> prev,\n"
"                               texture2d<float, access::sample> curr,\n"
"                               texture2d<float, access::sample> field,\n"
"                               float2 uv,float2 dims,float t,float2 cam,\n"
"                               float3 original,float3 next,float3 candidate) {\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float3 screen=mix(original,next,t);\n"
"    float delta=length(candidate-screen);\n"
"    if(delta<.034f || length(cam*dims)<5.f)return candidate;\n"
"    float4 local=field.sample(lin,uv);\n"
"    float same=length(original-next);\n"
"    if(same>.28f && local.z<.10f && lvMaterial(original-next)>.05f)return candidate;\n"
"    float2 motion=local.xy/max(.001f,local.z);\n"
"    float3 f=curr.sample(lin,uv-cam).rgb;\n"
"    float3 r=prev.sample(lin,uv+cam).rgb;\n"
"    float direct=length(original-f),reverse=length(next-r);\n"
"    float cross=min(direct,reverse);\n"
"    float opposed=max(direct,reverse);\n"
"    if(opposed<.036f && local.z<.10f && same>.08f)return candidate;\n"
"    float2 weighted=local.xy*local.z;\n"
"    float mass=local.z*local.z;\n"
"    float support=local.z;\n"
"    float agreement=0.f,blocked=0.f,material=0.f,rigid=0.f,spread=0.f;\n"
"    float2 du=1.f/dims;\n"
"    for(int k=0;k<4;k++){\n"
"        float2 at=uv+float2(k==0?-1:k==1?1:0,k==2?-1:k==3?1:0)*du*5.f;\n"
"        float4 patch=field.sample(lin,at);\n"
"        weighted+=patch.xy*patch.z;\n"
"        mass+=patch.z*patch.z;\n"
"        support=max(patch.z,support);\n"
"        float3 a=prev.sample(lin,at).rgb,b=curr.sample(lin,at).rgb;\n"
"        float sc=length(a-b);\n"
"        spread+=min(.14f,max(length(a-original),length(b-next)));\n"
"        float l=length(a-curr.sample(lin,at-cam).rgb),r0=length(b-prev.sample(lin,at+cam).rgb);\n"
"        float fail=mix(min(l,r0),max(l,r0),.22f);\n"
"        rigid+=smoothstep(.004f,.056f,sc-fail+.011f);\n"
"        agreement+=1.f-smoothstep(.03f,.105f,sc);\n"
"        blocked+=smoothstep(.012f,.070f,fail-.5f*sc);\n"
"        material+=1.f-smoothstep(.008f,.041f,lvMaterial(a-b));\n"
"    }\n"
"    float valid=smoothstep(.12f,.62f,mass);\n"
"    float2 v=mix(weighted/max(.001f,mass),motion,smoothstep(.20f,.64f,local.z))*du;\n"
"    if(length(v-cam)*dims.y<1.6f)return candidate;\n"
"    float3 a=prev.sample(lin,uv+t*v).rgb,b=curr.sample(lin,uv-(1.f-t)*v).rgb;\n"
"    float3 aligned=mix(a,b,t);\n"
"    float err=length(a-b);\n"
"    float fit=1.f-smoothstep(.035f,.138f,err);\n"
"    float coherentPatch=smoothstep(1.7f,3.55f,agreement)*smoothstep(.8f,2.4f,blocked);\n"
"    float coherentHue=smoothstep(2.f,3.8f,material)*(1.f-smoothstep(.008f,.038f,lvMaterial(original-next)));\n"
"    float steady=smoothstep(.9f,2.7f,agreement)*coherentHue;\n"
"    float backing=smoothstep(.7f,2.2f,blocked+smoothstep(.035f,.09f,cross));\n"
"    float staticMatch=max(coherentPatch,steady*backing)*(1.f-smoothstep(.06f,.19f,same));\n"
"    float dynamicMatch=fit*valid*smoothstep(.13f,.64f,support);\n"
"    float contrast=smoothstep(.04f,.135f,cross+.035f*blocked);\n"
"    float trust=max(staticMatch,dynamicMatch*contrast);\n"
"    if(coherentHue>.52f && delta>.09f && agreement>1.3f){\n"
"        float rejected=smoothstep(.012f,.062f,cross+.018f*blocked);\n"
"        trust=max(trust,coherentHue*rejected*(1.f-smoothstep(.08f,.23f,same)));\n"
"    }\n"
"    // When one endpoint is uncovered, require local agreement in both frames\n"
"    // and reject a long projection that conflicts with the surrounding material.\n"
"    float inside=smoothstep(1.7f,3.0f,agreement)*smoothstep(1.5f,3.35f,material);\n"
"    float conflict=smoothstep(.04f,.116f,opposed+.016f*blocked);\n"
"    float consistent=1.f-smoothstep(.055f,.16f,same);\n"
"    trust=max(trust,inside*consistent*conflict);\n"
"    float3 target=mix(screen,aligned,fit*valid*(1.f-smoothstep(.04f,.13f,length(aligned-screen)-same)));\n"
"    // A strong change of brightness alone is not evidence that the layer\n"
"    // vanished. At a narrow opening, reject an incompatible hue only if\n"
"    // both endpoints agree about the local material.\n"
"    float tint=lvMaterial(original-next);\n"
"    float displaced=lvMaterial(candidate-screen);\n"
"    float reliable=smoothstep(1.35f,3.10f,material)*(1.f-smoothstep(.012f,.04f,tint));\n"
"    float chroma=reliable*smoothstep(.028f,.074f,displaced-.55f*tint)*conflict;\n"
"    float layer=max(chroma,smoothstep(2.f,3.55f,agreement)*coherentHue*conflict);\n"
"    float3 nearest=t<.5f?original:next;\n"
"    float3 visible=mix(screen,nearest,smoothstep(.09f,.35f,same)*abs(2.f*t-1.f));\n"
"    target=mix(target,visible,layer*smoothstep(.012f,.043f,lvMaterial(target-screen)));\n"
"    trust=max(trust,layer);\n"
"    float correction=smoothstep(.022f,.075f,length(candidate-target));\n"
"    // Give reliable camera-aligned patches priority over stationary coincidences.\n"
"    float pan=smoothstep(.40f,2.4f,rigid+smoothstep(.005f,.06f,same-cross));\n"
"    float unreliable=1.f-smoothstep(.5f,2.15f,blocked);\n"
"    float compact=(1.f-smoothstep(.15f,.39f,spread))*smoothstep(1.7f,3.55f,material);\n"
"    float occlusion=compact*smoothstep(1.25f,2.85f,agreement)*smoothstep(.06f,.135f,opposed);\n"
"    float reject=max(pan,unreliable)*(1.f-occlusion);\n"
"    // Dense moving textures have coincidental matches at isolated taps.\n"
"    // Require tighter forward and reverse support when local contrast is high.\n"
"    float variance=smoothstep(.17f,.435f,spread);\n"
"    float weak=1.f-smoothstep(.75f,2.8f,blocked-rigid);\n"
"    reject=max(reject,variance*weak);\n"
"    // Keep ownership across illumination changes when the camera result\n"
"    // has a different material and independent neighbours corroborate it.\n"
"    float incompatible=min(lvMaterial(candidate-original),lvMaterial(candidate-next));\n"
"    float veto=smoothstep(.018f,.06f,incompatible-.4f*tint)*smoothstep(1.3f,3.2f,material);\n"
"    float strong=smoothstep(1.35f,3.35f,agreement)*smoothstep(.055f,.14f,opposed);\n"
"    reject*=1.f-max(veto,compact*strong);\n"
"    return mix(candidate,target,trust*correction*(1.f-reject));\n"
"}\n"
"// Look for a common translation across a textured patch at output resolution.\n"
"// Irregular taps avoid sampling one repeating column of a railing or window.\n"
"inline float lvPatchCost(texture2d<float, access::sample> a, texture2d<float, access::sample> b,\n"
"                        float2 center, float2 v, float t, float2 unit) {\n"
"    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
"    constexpr float2 taps[] = {float2(0),float2(-4,1),float2(4,-2),float2(2,4),float2(-1,-5),\n"
"      float2(-6,-4),float2(6,5),float2(-5,6),float2(7,-6),float2(-11,3),float2(10,0),\n"
"      float2(1,-10),float2(-2,10),float2(12,-8),float2(-9,-7),float2(8,9)};\n"
"    float2 p=center+round(t*v)*unit, q=p-v*unit;\n"
"    float sum=0.f;\n"
"    for(int i=0;i<16;++i){\n"
"        float2 offset=taps[i]*unit;\n"
"        float3 err=abs(a.sample(s,p+offset).rgb-b.sample(s,q+offset).rgb);\n"
"        sum+=min(.24f,dot(err,float3(.30f,.50f,.20f)));\n"
"    }\n"
"    return sum/16.f;\n"
"}\n"
"kernel void fg_rigid(texture2d<float, access::sample> a [[texture(0)]],\n"
"                     texture2d<float, access::sample> b [[texture(1)]],\n"
"                     texture2d<float, access::write> field [[texture(8)]],\n"
"                     constant float &t [[buffer(0)]],device const float4 *camera [[buffer(1)]],\n"
"                     uint2 gid [[thread_position_in_grid]]){\n"
"    if(gid.x>=field.get_width() || gid.y>=field.get_height())return;\n"
"    float2 dims=float2(a.get_width(),a.get_height()),unit=1.f/dims;\n"
"    float2 cam=camera[0].xy*dims/camera[2].zw;\n"
"    float speed=max(abs(cam.x),abs(cam.y));\n"
"    if(camera[0].w>.5f || speed<1.5f || speed>36.f || camera[0].z<.30f ||\n"
"       length(camera[1].xy)>.004f || length(camera[1].zw)>1.5f){\n"
"        field.write(float4(0.f),gid);return;\n"
"    }\n"
"    float2 center=(float2(gid)*10.f+5.5f)*unit;\n"
"    float2 axis=cam/speed;\n"
"    float still=lvPatchCost(a,b,center,float2(0),t,unit);\n"
"    if(still<.006f){ field.write(float4(0.f),gid);return; }\n"
"    float2 best=round(cam);\n"
"    float low=lvPatchCost(a,b,center,best,t,unit);\n"
"    float limit=min(40.f,max(16.f,speed*1.65f));\n"
"    for(float i=2.f;i<=limit;i+=2.f){\n"
"        float2 v=round(axis*i);\n"
"        float cost=lvPatchCost(a,b,center,v,t,unit)+.00013f*abs(i-speed);\n"
"        if(cost<low){low=cost;best=v;}\n"
"    }\n"
"    float2 seed=best;\n"
"    for(int i=0;i<4;i++){\n"
"        float2 v=seed+float2(i==0?-1:i==1?1:0,i==2?-1:i==3?1:0);\n"
"        float cost=lvPatchCost(a,b,center,v,t,unit)+.00075f;\n"
"        if(cost<low){low=cost;best=v;}\n"
"    }\n"
"    float trust=(1.f-smoothstep(.009f,.034f,low))*smoothstep(.20f,.66f,1.f-low/still);\n"
"    field.write(float4(best,trust,low),gid);\n"
"}\n"
"kernel void fg_warp_rgba16f(texture2d<float, access::sample> prevTex [[texture(0)]],\n"
"                            texture2d<float, access::sample> currTex [[texture(1)]],\n"
"                            texture2d<float, access::sample> fwdFlow [[texture(2)]],\n"
"                            texture2d<float, access::sample> bwdFlow [[texture(3)]],\n"
"                            texture2d<float, access::sample> uiMask [[texture(4)]],\n"
"                            texture2d<float, access::write> outTex [[texture(5)]],\n"
"                            texture2d<float, access::sample> shortField [[texture(6)]],\n"
"                            texture2d<float, access::sample> surface [[texture(7)]],\n"
"                            texture2d<float, access::read> rigid [[texture(8)]],\n"
"                             constant float &t [[buffer(0)]], constant uint &options [[buffer(2)]],\n"
"                            device const float4 *camera [[buffer(1)]],\n"
"                            uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w=outTex.get_width(),h=outTex.get_height();\n"
"    if(gid.x>=w || gid.y>=h)return;\n"
"    // Take persistent, high-contrast reticle strokes before any motion fast path.\n"
"    if((options&2u) && camera[0].w<.5f && all(abs(int2(gid)-int2(w,h)/2)<int(h/28u))){\n"
"        float2 sz=float2(w,h),at=(float2(gid)+.5f)/sz;\n"
"        float3 a=prevTex.read(gid).rgb,b=currTex.read(gid).rgb;\n"
"        float l=smaa_luma(a),r=smaa_luma(b);\n"
"        if(min(l,r)>.52f && max(l,r)>.70f && abs(l-r)<.32f){\n"
"            // Preserve a contour with changing coverage if the brighter\n"
"            // neighbour exists on the same side in both exposures.\n"
"            bool fixed=fgInk(prevTex,currTex,at,sz)>.65f;\n"
"            for(int j=0;j<4 && !fixed;j++){\n"
"                int2 step=int2(j==0?-1:j==1?1:0,j==2?-1:j==3?1:0);\n"
"                uint2 n=uint2(int2(gid)+step);\n"
"                uint2 m=uint2(int2(gid)-step*3);\n"
"                float peak=min(smaa_luma(prevTex.read(n).rgb),smaa_luma(currTex.read(n).rgb));\n"
"                float outer=max(smaa_luma(prevTex.read(m).rgb),smaa_luma(currTex.read(m).rgb));\n"
"                fixed=peak>.85f && peak-outer>.26f;\n"
"            }\n"
"            if(fixed){outTex.write(float4(mix(a,b,t),1.f),gid);return;}\n"
"        }\n"
"    }\n"
"    if((options&1u) && camera[0].w<.5f){\n"
"        float4 patch=rigid.read(gid/10u);\n"
"        // An undersampled tile can land between the strands of a wire.\n"
"        // Permit a neighbour to supply velocity only. Validate colour and\n"
"        // motion at this pixel before using the candidate.\n"
"        // On rapid, nonuniform pans the layer resolver is more reliable.\n"
"        float2 speed=abs(camera[0].xy*float2(w,h)/camera[2].zw);\n"
"        float turn=length(camera[1].xy);\n"
"        bool consistent=camera[5].w>.20f;\n"
"        bool simple=turn<.0008f && length(camera[1].zw)<.35f;\n"
"        bool stable=max(speed.x,speed.y)>4.f && (consistent || simple) &&\n"
"            (camera[2].y<.40f || (consistent && simple && camera[2].x<.020f));\n"
"        // Two insertions expose thin ridges at different subpixel phases.\n"
"        // Match polarity on both sides and reject moving UI or local depth edges.\n"
"        if(abs(t-.5f)>.1f && simple && camera[0].z>.66f && camera[2].x<.02f &&\n"
"           max(speed.x,speed.y)>4.f && max(speed.x,speed.y)<32.f){\n"
"            constexpr sampler linearTap(coord::normalized,address::clamp_to_edge,filter::linear);\n"
"            float2 sz=float2(w,h),at=(float2(gid)+.5f)/sz;\n"
"            float2 motion=camera[0].xy/camera[2].zw;\n"
"            float2 p=at+t*motion,q=p-motion;\n"
"            float3 a=prevTex.sample(linearTap,p).rgb,b=currTex.sample(linearTap,q).rgb;\n"
"            float3 c=prevTex.read(gid).rgb,d=currTex.read(gid).rgb;\n"
"            float l=smaa_luma(a),r=smaa_luma(b);\n"
"            if(abs(l-r)<.065f && max(smaa_luma(c)-l,smaa_luma(d)-r)>.095f &&\n"
"               any(abs(at-.5f)*sz>sz.y*.085f) && uiMask.sample(linearTap,at).g<.18f &&\n"
"               all(min(p,q)>6.f/sz) && all(max(p,q)<1.f-6.f/sz)){\n"
"                float2 line=min(-fgRidge(prevTex,p,5.f/sz,l),-fgRidge(currTex,q,5.f/sz,r));\n"
"                if(max(line.x,line.y)>.13f && length(a-b)<.10f &&\n"
"                   length(c-currTex.sample(linearTap,at-motion).rgb)<.12f &&\n"
"                   length(d-prevTex.sample(linearTap,at+motion).rgb)<.12f){\n"
"                    outTex.write(float4(mix(a,b,t),1.f),gid);return;\n"
"                }\n"
"            }\n"
"        }\n"
"        bool borrowed=patch.z<=.45f;\n"
"        if(stable && borrowed && max(speed.x,speed.y)<=36.f &&\n"
"           camera[0].z>.30f && camera[0].z<.72f &&\n"
"           length(camera[1].zw)<.5f && length(camera[1].xy)<.001f){\n"
"            int2 cell=int2(gid/10u);\n"
"            int2 side=select(int2(-1),int2(1),gid%10u>=5u);\n"
"            int2 extent=int2(rigid.get_width(),rigid.get_height())-1;\n"
"            for(int j=1;j<=3;j++){\n"
"                int2 neighbor=cell+side*int2(j&1,j>>1);\n"
"                float4 other=rigid.read(uint2(clamp(neighbor,int2(0),extent)));\n"
"                if(other.z>.90f && other.w<.007f && other.z>patch.z)patch=other;\n"
"            }\n"
"        }\n"
"        if(patch.z>.45f){\n"
"            constexpr sampler reg(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"            float2 inv=1.f/float2(w,h),at=(float2(gid)+.5f)*inv;\n"
"            float2 shift=patch.xy*inv;\n"
"            // Do not quantize a smooth subpixel pan to integer tile motion.\n"
"            // Accept the camera trajectory only in the same velocity layer.\n"
"            bool refine=stable && camera[0].z>.64f && camera[3].y<.5f && camera[2].x<.037f;\n"
"            float2 arc=0.f;\n"
"            if(refine){\n"
"                float4 path=lvCameraPath(at,t,camera);\n"
"                float diff=length((path.xy-shift)/inv);\n"
"                float weight=(1.f-smoothstep(.55f,1.4f,diff))*smoothstep(.64f,.82f,camera[0].z);\n"
"                shift=mix(shift,path.xy,weight);\n"
"                arc=weight*path.zw;\n"
"                // Off-centre phases on long pairs have uncertain acceleration.\n"
"                if(abs(t-.5f)>.1f){\n"
"                    arc=clamp(arc,-.12f*inv,.12f*inv);\n"
"                    shift=mix(patch.xy*inv,shift,smoothstep(.72f,.92f,camera[0].z));\n"
"                }\n"
"            }\n"
"            float2 p=at+arc+t*shift,q=p-shift;\n"
"            if(all(min(p,q)>=.5f*inv) && all(max(p,q)<=1.f-.5f*inv)){\n"
"                float3 a=prevTex.sample(reg,p).rgb,b=currTex.sample(reg,q).rgb;\n"
"                float3 err=abs(a-b);\n"
"                if(max(err.r,max(err.g,err.b)) < .030f+.110f*patch.z){\n"
"                    // Matching endpoints behind a glyph or stationary foreground\n"
"                    // are insufficient evidence to replace the visible surface.\n"
"                    float3 c=prevTex.sample(reg,at).rgb,d=currTex.sample(reg,at).rgb;\n"
"                    float2 mask=uiMask.sample(reg,at).rg;\n"
"                    float2 dc=abs(at-.5f)*float2(w,h);\n"
"                    bool scope=(options&2u) && max(dc.x,dc.y)<float(h)*.055f+length(patch.xy);\n"
"                    bool locked=length(c-d)<.064f && length(c-a)>.09f;\n"
"                    bool ink=mask.g>.22f || (scope && mask.r>.10f);\n"
"                    // Repeated features can put equal colours at a fixed screen point.\n"
"                    // Override the stationary lock only when the full trajectory\n"
"                    // also explains both observations, outside the sight region.\n"
"                    bool allow=!borrowed;\n"
"                    if(stable && !scope && (borrowed || ink || locked) && patch.z>.65f &&\n"
"                       patch.w<.018f && all(at-abs(shift)>=inv) && all(at+abs(shift)<=1.f-inv)){\n"
"                        float2 v=shift;\n"
"                        float3 f=currTex.sample(reg,at-v).rgb;\n"
"                        float3 r=prevTex.sample(reg,at+v).rgb;\n"
"                        float loop=max(length(f-c),length(r-d));\n"
"                        float limit=borrowed ? .054f : .10f;\n"
"                        if(loop<limit && length(a-b)<limit){\n"
"                            allow=true;\n"
"                            ink=false;locked=false;\n"
"                        }\n"
"                    }\n"
"                    if(allow && !ink && !locked){\n"
"                        float3 value=refine ? fgPair(prevTex,currTex,p,q,a,b,t,float2(w,h)) : mix(a,b,t);\n"
"                        outTex.write(float4(value,1.f),gid);\n"
"                        return;\n"
"                    }\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
// LV_SAMPLE_BEGIN
"    if(camera[0].w<.5f && camera[5].z>.65f){\n"
"        constexpr sampler steady(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
"        float2 at=(float2(gid)+.5f)/float2(w,h);\n"
"        float3 now=currTex.sample(steady,at).rgb;\n"
"        float3 before=prevTex.sample(steady,at).rgb;\n"
"        if(length(before-now)<.055f && length(fwdFlow.sample(steady,at).xy)+length(bwdFlow.sample(steady,at).xy)<.24f){\n"
"            float2 step=2.f/float2(w,h);\n"
"            float3 a=prevTex.sample(steady,at+step).rgb-currTex.sample(steady,at+step).rgb;\n"
"            float3 b=prevTex.sample(steady,at-step).rgb-currTex.sample(steady,at-step).rgb;\n"
"            if(max(length(a),length(b))<.080f){\n"
"                outTex.write(float4(mix(before,now,t),1.f),gid);\n"
"                return;\n"
"            }\n"
"        }\n"
"    }\n"
"    if((options&1u) && lvSweep(camera)){\n"
"        constexpr sampler tap(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float2 dims=float2(w,h), uv=(float2(gid)+.5f)/dims;\n"
"        float4 path=lvCameraPath(uv,t,camera);\n"
"        float4 fit=surface.sample(tap,uv);\n"
"        float2 speed=path.xy+fit.xy/dims;\n"
"        float2 p=uv+path.zw+t*speed,q=p-speed;\n"
"        float3 a=prevTex.sample(tap,p).rgb,b=currTex.sample(tap,q).rgb;\n"
"        float3 c=prevTex.sample(tap,uv).rgb,d=currTex.sample(tap,uv).rgb;\n"
"        float2 dc=abs(uv-.5f)*dims,dp=abs(p-.5f)*dims,dq=abs(q-.5f)*dims;\n"
"        bool scope=(options&2u) && min(max(dc.x,dc.y),min(max(dp.x,dp.y),max(dq.x,dq.y)))<dims.y*.055f;\n"
"        float4 local=(options&4u)?shortField.sample(tap,uv):float4(0.f);\n"
"        float2 mask=uiMask.sample(tap,uv).rg;\n"
"        bool validP=all(p>=0.f)&&all(p<=1.f), validQ=all(q>=0.f)&&all(q<=1.f);\n"
"        float err=length(a-b);\n"
"        bool foreground=local.z>.20f && local.w>.023f && (fit.z>.060f || err>.26f);\n"
"        if(camera[3].z>=2.f && camera[2].x<.115f && camera[0].z<.50f && (options&4u)){\n"
"            float2 lateral=float2(10.f,10.f)/dims;\n"
"            float nearby=0.f;\n"
"            for(int j=0;j<4;j++){\n"
"                float2 d=float2(j<2?1:-1,j%2==0?1:-1)*lateral;\n"
"                float4 patch=shortField.sample(tap,uv+d);\n"
"                nearby+=patch.z*smoothstep(.018f,.05f,patch.w);\n"
"            }\n"
"            foreground=foreground || (nearby>.75f && local.z>.15f);\n"
"        }\n"
"        // An occluded camera endpoint must go through the layer resolver.\n"
"        // This decision also applies near the reticle and at glyph positions\n"
"        // in either input. Never advect static text into the moving background.\n"
"        bool layers=(options&4u) && camera[3].z>=2.f;\n"
"        bool depth=layers && camera[2].x<.115f && length(camera[1].zw)>.34f*length(camera[0].xy);\n"
"        bool hidden=false;\n"
"        if(layers && camera[0].z>.43f){\n"
"            hidden=(depth || local.z>.15f || camera[2].x>.015f) && lvOccluded(prevTex,currTex,uv,speed,c,d,mix(a,b,t));\n"
"            if(depth){\n"
"                float occ=max(local.z,max(shortField.sample(tap,p).z,shortField.sample(tap,q).z));\n"
"                hidden=hidden || occ>.12f || fit.z>.064f || err>.185f;\n"
"            }\n"
"        }\n"
"        // A thin wire can line up with itself for one pair. If the camera\n"
"        // explains nearly the entire frame, demand an actual stroke at rest.\n"
"        float glyph=mask.g;\n"
"        if(err>.08f || fit.z>.03f)glyph=max(glyph,max(uiMask.sample(tap,p).g,uiMask.sample(tap,q).g));\n"
"        // Preserve the dedicated reticle path when the image is translating\n"
"        // rigidly. Subpixel motion of a dark line is not a glyph detection.\n"
"        bool uniformPan=camera[2].x<.010f || (camera[3].z<2.f && camera[0].z>.72f);\n"
"        if(scope && !depth && !hidden)glyph=0.f;\n"
"        if(uniformPan && glyph>=.045f){\n"
"            float delta=length(c-d);\n"
"            float lum=smaa_luma(mix(c,d,t));\n"
"            if(delta>.08f || lum<.93f || mask.g<.35f)glyph=0.f;\n"
"        }\n"
"        if((!foreground || (scope && !depth)) && !hidden && glyph<.045f){\n"
"            float3 transported=validP&&validQ?fgPair(prevTex,currTex,p,q,a,b,t,dims):validP?a:b;\n"
"            // A stationary flat patch is not evidence of an overlay.\n"
"            float lock=0.f;\n"
"            if((scope || max(mask.r,mask.g)>.14f) && length(c-d)<.19f){\n"
"                float2 y=float2(smaa_luma(c),smaa_luma(d));\n"
"                float same=0.f,edge=0.f;\n"
"                for(int i=0;i<4;i++){\n"
"                    float2 o=float2(i==0?1:i==1?-1:0,i==2?1:i==3?-1:0)*3.5f/dims;\n"
"                    float2 g=float2(smaa_luma(prevTex.sample(tap,uv+o).rgb),smaa_luma(currTex.sample(tap,uv+o).rgb));\n"
"                    same+=abs(g.x-g.y);\n"
"                    if((g.x-y.x)*(g.y-y.y)>0.f)edge=max(edge,min(abs(g.x-y.x),abs(g.y-y.y)));\n"
"                }\n"
"                lock=smoothstep(.018f,.06f,edge)*(1.f-smoothstep(.035f,.19f,same+length(c-d)));\n"
"            }\n"
"            if(scope){\n"
"                float ink=max(fgFixedPatch(prevTex,currTex,uv,dims),fgInk(prevTex,currTex,uv,dims));\n"
"                float left=max(fgFixedPatch(prevTex,currTex,p,dims),fgInk(prevTex,currTex,p,dims));\n"
"                float right=max(fgFixedPatch(prevTex,currTex,q,dims),fgInk(prevTex,currTex,q,dims));\n"
"                float2 rp=abs(p-.5f)*dims,rq=abs(q-.5f)*dims;\n"
"                bool atP=max(rp.x,rp.y)<dims.y*.041f, atQ=max(rq.x,rq.y)<dims.y*.041f;\n"
"                if(atP!=atQ && err>.04f)\n"
"                    transported=atP?b:a;\n"
"                else\n"
"                    transported=mix(transported,left>right?b:a,abs(left-right));\n"
"                lock=max(lock,max(ink,min(left,right)));\n"
"            }\n"
"            if(layers && mask.g<.22f && (camera[2].x>.010f || local.z>.20f))\n"
"                transported=lvVisibleSurface(prevTex,currTex,shortField,uv,dims,t,speed,c,d,transported);\n"
"            outTex.write(float4(mix(transported,mix(c,d,t),lock),1.f),gid);return;\n"
"        }\n"
"    }\n"
"    float3 value=fgWarp(prevTex,currTex,fwdFlow,bwdFlow,uiMask,w,h,surface,shortField,t,options,camera,gid);\n"
"    float2 dims=float2(w,h), uv=(float2(gid)+.5f)/dims;\n"
"    float2 dc=abs(uv-.5f)*dims;\n"
"    bool center=(options&2u) && camera[3].x>=2.f && max(dc.x,dc.y)<dims.y*.065f;\n"
"    bool layers=(options&4u) && camera[2].y>=.12f && !(camera[3].y<.5f && camera[0].z>.72f && camera[2].x<.010f);\n"
"    if((center || layers) && camera[0].w<.5f){\n"
"        constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float3 a=prevTex.sample(lin,uv).rgb,b=currTex.sample(lin,uv).rgb;\n"
"        float3 excess=value-clamp(value,min(a,b),max(a,b));\n"
"        float distance=length(excess);\n"
"        if(layers && distance>.07f){\n"
"            float4 patch=shortField.sample(lin,uv);\n"
"            float2 v=patch.xy/max(patch.z,.0001f)/dims;\n"
"            float3 pa=prevTex.sample(lin,uv+t*v).rgb;\n"
"            float3 pb=currTex.sample(lin,uv-(1.f-t)*v).rgb;\n"
"            float3 local=mix(pa,pb,t);\n"
"            float support=smoothstep(.06f,.46f,patch.z)*(1.f-smoothstep(.11f,.26f,length(pa-pb)));\n"
"            float3 error=value-clamp(value,min(pa,pb),max(pa,pb));\n"
"            float veto=support*smoothstep(.06f,.18f,length(error));\n"
"            value=mix(value,local,veto);\n"
"        }\n"
"    }\n"
"    if(layers && camera[3].y<.5f && camera[0].w<.5f){\n"
"        constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float3 a=prevTex.sample(lin,uv).rgb,b=currTex.sample(lin,uv).rgb;\n"
"        // A crossing can put the unwarped endpoints on opposite sides.\n"
"        // Locate the midpoint edge from a neighbour's motion instead of\n"
"        // returning a mix of two unrelated unwarped colours.\n"
"        float3 cross=a-b;\n"
"        if(camera[3].z>=3.f && !center && length(cross-smaa_luma(cross))>.095f){\n"
"            float4 centre=shortField.sample(lin,uv);\n"
"            float2 vel=centre.xy*centre.z;\n"
"            float weight=centre.z*centre.z;\n"
"            float peak=centre.z;\n"
"            for(int j=0;j<4;j++){\n"
"                float2 offset=float2(j==0?-1:j==1?1:0,j==2?-1:j==3?1:0)*8.f/dims;\n"
"                float4 neighbour=shortField.sample(lin,uv+offset);\n"
"                vel+=neighbour.xy*neighbour.z;\n"
"                weight+=neighbour.z*neighbour.z;\n"
"                peak=max(neighbour.z,peak);\n"
"            }\n"
"            if(weight>.30f && peak>.46f){\n"
"                vel/=weight;\n"
"                float3 u=prevTex.sample(lin,uv+vel*t/dims).rgb;\n"
"                float3 v=currTex.sample(lin,uv-vel*(1.f-t)/dims).rgb;\n"
"                float3 dif=u-v;\n"
"                float q=length(dif-smaa_luma(dif))+.18f*length(dif);\n"
"                float trust=smoothstep(.38f,1.08f,weight)*(1.f-smoothstep(.038f,.102f,q));\n"
"                float3 d=mix(u,v,t)-mix(a,b,t);\n"
"                float hue=length(d-smaa_luma(d));\n"
"                float motion=length(cross-smaa_luma(cross));\n"
"                trust*=smoothstep(.06f,.19f,motion-1.08f*hue);\n"
"                value=mix(value,mix(u,v,t),trust);\n"
"            }\n"
"        }\n"
"        // A projected colour outside the chroma span of both endpoints\n"
"        // is suspect only near a separately moving layer. Borrow its velocity,\n"
"        // never the neighbour's colour. Use the local sample if both views agree.\n"
"        float3 colorDelta=a-b;\n"
"        float3 centerColor=mix(a,b,t);\n"
"        float3 leak=value-centerColor;\n"
"        float distanceChroma=length(leak-smaa_luma(leak))-.50f*length(colorDelta-smaa_luma(colorDelta));\n"
"        if(camera[3].z>=3.f && !center && distanceChroma>.054f){\n"
"            float4 at=shortField.sample(lin,uv);\n"
"            float2 velocity=at.xy*at.z;\n"
"            float weight=at.z*at.z;\n"
"            float support=at.z;\n"
"            for(int j=0;j<8;j++){\n"
"                float2 off=float2(j%2==0?1:-1,j%4<2?1:-1)*.71f;\n"
"                if(j>=4)off=float2(j==4?1:j==5?-1:0,j==6?1:j==7?-1:0);\n"
"                float4 tap=shortField.sample(lin,uv+off*11.f/dims);\n"
"                support=max(support,tap.z);\n"
"                velocity+=tap.xy*tap.z;\n"
"                weight+=tap.z*tap.z;\n"
"            }\n"
"            if(support>.54f && weight>1.3f && (at.z>.06f || distanceChroma>.14f)){\n"
"                velocity/=max(.001f,weight);\n"
"                float3 x=prevTex.sample(lin,uv+velocity*t/dims).rgb;\n"
"                float3 y=currTex.sample(lin,uv-velocity*(1.f-t)/dims).rgb;\n"
"                float3 diff=x-y;\n"
"                float3 target=mix(x,y,t);\n"
"                float3 residual=target-centerColor;\n"
"                float noise=length(diff-smaa_luma(diff))+.10f*length(diff);\n"
"                float affinity=length(residual-smaa_luma(residual));\n"
"                float quality=(1.f-smoothstep(.03f,.11f,noise))*(1.f-smoothstep(.04f,.10f,affinity));\n"
"                float strength=smoothstep(.054f,.125f,distanceChroma)*smoothstep(.54f,.80f,support);\n"
"                value=mix(value,target,strength*quality);\n"
"            }\n"
"        }\n"
"        float3 ab=a-b,mid=mix(a,b,t),delta=value-mid;\n"
"        float hue=length(delta-smaa_luma(delta));\n"
"        float variance=length(ab-smaa_luma(ab));\n"
"        float risk=smoothstep(.080f,.18f,hue-.55f*variance);\n"
"        if(risk>.01f){\n"
"            float2 d=8.f/dims;\n"
"            float ownership=0.f;\n"
"            for(int k=0;k<4;k++){\n"
"                float2 offset=float2(k==0?-1:k==1?1:0,k==2?-1:k==3?1:0)*d;\n"
"                ownership=max(ownership,shortField.sample(lin,uv+offset).z);\n"
"            }\n"
"            value=mix(value,mid,risk*smoothstep(.12f,.58f,ownership));\n"
"        }\n"
"    }\n"
// LV_HYBRID_BEGIN
"    // Learned visibility. A rejected candidate keeps the local reconstruction.\n"
"    if((options&1u) && camera[0].w<.5f && camera[3].y<.5f &&\n"
"       !center && abs(t-.5f)<.06f) do {\n"
"        constexpr sampler linearUV(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        constexpr bool collectRows=false;\n"
"        float2 grid=camera[2].zw;\n"
"        bool parallax=camera[0].z<=.21f;\n"
"        float2 delta,bend;\n"
"        float2 left,right;\n"
"        if(parallax){\n"
"            left=bwdFlow.sample(linearUV,uv).xy;\n"
"            right=fwdFlow.sample(linearUV,uv).xy;\n"
"            float2 motion=.5f*(right-left);\n"
"            float2 l=-bwdFlow.sample(linearUV,uv+t*motion/grid).xy;\n"
"            float2 r=fwdFlow.sample(linearUV,uv-(1.f-t)*motion/grid).xy;\n"
"            delta=.5f*(l+r);\n"
"            bend=0.f;\n"
"        }else{\n"
"            float2 pos=(uv-.5f)*grid;\n"
"            float radius=.5f*grid.x;\n"
"            float2 shift=camera[0].xy,coeff=camera[1].xy,curve=camera[1].zw;\n"
"            delta=shift;\n"
"            // Frame-uniform. A zero lens term is common on pans and rolls.\n"
"            bool curved=any(curve!=0.f);\n"
"            for(int iter=0;iter<3;iter++){\n"
"                float2 at=pos-(1.f-t)*delta;\n"
"                delta=shift+similarity(at,coeff);\n"
"                if(curved)delta+=cameraLens(at/radius,shift,curve,radius);\n"
"            }\n"
"            float2 n=pos/radius;\n"
"            float2 acceleration=similarity(delta,coeff)+(delta*dot(n,curve)+n*dot(delta,curve))/radius;\n"
"            float2 drift=camera[4].xy+similarity(pos,camera[4].zw)+n*dot(n,camera[5].xy);\n"
"            bend=.5f*t*(1.f-t)*(acceleration-drift);\n"
"        }\n"
"        float speed=length(delta);\n"
"        if(!(speed>1.65f))break;\n"
"        float2 p=uv+(bend+t*delta)/grid, q=uv+(bend-(1.f-t)*delta)/grid;\n"
"        if(!(all(min(p,q)>.001f) && all(max(p,q)<.999f)))break;\n"
"        float3 a=prevTex.sample(linearUV,p).rgb,b=currTex.sample(linearUV,q).rgb;\n"
"        if(!(length(value-.5f*(a+b))>.008f))break;\n"
"        float2 mask=max(uiMask.sample(linearUV,uv).rg,max(uiMask.sample(linearUV,p).rg,uiMask.sample(linearUV,q).rg));\n"
"        if(!(mask.x<.34f && mask.y<.16f))break;\n"
"        if((options&2u) && (fgStroke(prevTex,currTex,p,dims)||fgStroke(prevTex,currTex,q,dims)||fgStroke(prevTex,currTex,uv,dims)))break;\n"
"\n"
"        // Test the actual FP32 trust factors. Collection still needs zero-trust rows.\n"
"        float3 rawA=prevTex.sample(linearUV,uv).rgb,rawB=currTex.sample(linearUV,uv).rgb;\n"
"        float3 anchor=.5f*(rawA+rawB),pred=value-anchor;\n"
"        float3 rawD=rawA-rawB;\n"
"        float predLength=length(pred);\n"
"        float2 local=(options&4u)?shortField.sample(linearUV,uv).zw:float2(0.f);\n"
"        float staticGuard=smoothstep(.06f,.28f,local.x)*(1.f-smoothstep(.04f,.13f,predLength));\n"
"        if(!collectRows && staticGuard==1.f)break;\n"
"\n"
"        if(!parallax){\n"
"            left=bwdFlow.sample(linearUV,uv).xy;\n"
"            right=fwdFlow.sample(linearUV,uv).xy;\n"
"        }\n"
"        float2 centerError=min(float2(length(left+delta),length(right-delta))*.30f,2.f);\n"
"        float differentLayer=smoothstep(.35f,1.3f,min(centerError.x,centerError.y));\n"
"        float anchorError=min(predLength*3.f,2.f);\n"
"        float followsLocal=1.f-smoothstep(.12f,.42f,anchorError);\n"
"        float layerTrust=1.f-differentLayer*max(followsLocal,smoothstep(.07f,.27f,local.x));\n"
"        if(!collectRows && layerTrust==0.f)break;\n"
"\n"
"        // Finish each flow group before the patch loops so only its features stay live.\n"
"        float4 features4=float4(centerError,min(float2(length(left+right),length(left-right))*.30f,2.f));\n"
"        float2 fp=-bwdFlow.sample(linearUV,p).xy,fq=fwdFlow.sample(linearUV,q).xy;\n"
"        float2 flowError=min(float2(length(fp-delta),length(fq-delta))*.35f,2.f);\n"
"        float flowMatch=1.f-smoothstep(.6f,1.9f,min(flowError.x,flowError.y));\n"
"        float4 features1=float4(flowError,min(float2(length(fp-fq)*.35f,speed*.09f),2.f));\n"
"        float2 du=1.f/dims;\n"
"        // Keep fgPatch's original sampling coordinates, including its centre.\n"
"        float aligned=min(fgPatch(prevTex,currTex,uv+bend/grid,du,delta*dims/grid,t)*12.f,2.f);\n"
"        float support=max(flowMatch,1.f-smoothstep(.23f,.65f,aligned));\n"
"        if(!collectRows && support==0.f)break;\n"
"\n"
"        // Only surviving pixels need the static patch and the remaining features.\n"
"        float sum=0.f;\n"
"        for(int k=0;k<4;k++){\n"
"            float2 offset=float2(k==0?-1:k==1?1:0,k==2?-1:k==3?1:0)*du*4.f;\n"
"            float3 diff=abs(prevTex.sample(linearUV,uv+offset).rgb-currTex.sample(linearUV,uv+offset).rgb);\n"
"            sum+=min(.14f,max(diff.r,max(diff.g,diff.b)));\n"
"        }\n"
"        float3 centerDiff=abs(rawD);\n"
"        sum+=min(.14f,max(centerDiff.r,max(centerDiff.g,centerDiff.b)));\n"
"        float predHue=length(pred-smaa_luma(pred));\n"
"        float3 da=a-anchor,db=b-anchor,err=a-b;\n"
"        float4 features0=min(float4(camera[0].z,local.x,length(err)*3.f,length(err-smaa_luma(err))*5.f),2.f);\n"
"        float4 features2=min(float4(length(value-a)*3.f,length(value-b)*3.f,anchorError,length(rawD)*3.f),2.f);\n"
"        float4 features3=min(float4(length(da-smaa_luma(da)),length(db-smaa_luma(db)),length(da),length(db))*float4(6.f,6.f,3.f,3.f),2.f);\n"
"        float4 features5=min(float4(sum*.2f*12.f,aligned,predHue*6.f,local.y*9.f),2.f);\n"
"        // 24 input features, 16 ReLU units, 3 convex mixture logits.\n"
"        half4 h0=max(half4(0.h),half4(-0.2420662h,0.1678759h,0.0124168h,0.0296268h)+half4x4(half4(-0.0909568h,-0.6750966h,-0.0731149h,0.1272143h),half4(2.6876304h,-0.1313555h,-0.0032285h,-0.6509915h),half4(0.6942305h,-0.1592192h,-0.6515936h,0.4497898h),half4(-0.3401868h,0.7420625h,0.0211739h,-0.4081535h))*half4(features0)+half4x4(half4(-0.0879756h,-0.2011770h,-0.4761476h,-0.4940630h),half4(-0.0904546h,-0.0463896h,-0.2126271h,0.1246265h),half4(0.0955038h,-0.0119388h,0.1104746h,0.1803983h),half4(-0.0888714h,-0.4359679h,-0.0558098h,-0.3535898h))*half4(features1)+half4x4(half4(-0.2608721h,0.2689431h,-0.1003883h,-0.0575502h),half4(-0.3657260h,0.5208772h,-0.3040105h,-0.0023570h),half4(-0.0745799h,0.3050564h,0.0483683h,0.1052536h),half4(0.5581021h,0.2669480h,-0.6199200h,0.1268416h))*half4(features2)+half4x4(half4(0.5925109h,-1.2430683h,-0.2157245h,0.2652981h),half4(0.6066843h,-0.0572706h,-0.4332795h,0.1291386h),half4(0.0680191h,0.0033706h,0.3781246h,0.2257976h),half4(0.1304909h,0.0762483h,-0.1562683h,-0.2485721h))*half4(features3)+half4x4(half4(-0.0081271h,0.1190276h,-0.3860529h,0.2064918h),half4(0.0725970h,-0.0073904h,-0.2221574h,-0.3914994h),half4(0.0306170h,-0.2390357h,0.0977053h,-0.2834387h),half4(-0.6788698h,-0.1086725h,-0.4607304h,-0.2762363h))*half4(features4)+half4x4(half4(0.3058290h,-0.2269070h,0.0567069h,-0.3904749h),half4(0.0356315h,0.2743517h,0.4547053h,-0.2856748h),half4(-0.0103705h,0.4845764h,0.0734937h,-0.4435652h),half4(-0.3723866h,0.8095388h,0.1548072h,-0.3445343h))*half4(features5));\n"
"        half4 h1=max(half4(0.h),half4(-0.1937260h,-0.0288923h,0.5523829h,-0.0012481h)+half4x4(half4(-2.4623652h,-1.5612570h,0.6562033h,0.2273375h),half4(-1.5295630h,-0.6899804h,-2.7988167h,0.4056519h),half4(0.0137553h,-0.2702739h,0.1081555h,0.3567843h),half4(0.2332416h,1.0630987h,-0.5176743h,0.4862224h))*half4(features0)+half4x4(half4(-0.1058305h,0.4396552h,0.4355019h,-0.0719644h),half4(-0.0212112h,0.1065358h,0.4209898h,-0.4293248h),half4(0.2471911h,-0.0264537h,-1.3070108h,-0.0915930h),half4(0.0268019h,-0.3646622h,-0.0631689h,0.0642543h))*half4(features1)+half4x4(half4(0.1952949h,0.2529112h,-0.1058450h,-0.1201953h),half4(0.0443245h,-0.2407854h,-0.0278331h,-0.4912549h),half4(0.9799805h,0.5825301h,0.5963475h,-0.4900264h),half4(0.7860526h,-0.0265187h,-0.0333307h,-0.3518915h))*half4(features2)+half4x4(half4(0.2898752h,-0.2640350h,-0.8320112h,1.2425637h),half4(0.3000625h,-1.2479612h,-0.7340518h,-1.4340334h),half4(-0.6242049h,-0.0213364h,-0.2783631h,0.1462002h),half4(-0.5845983h,0.1231676h,-0.2317843h,0.4061745h))*half4(features3)+half4x4(half4(0.1458253h,0.4110445h,-0.1275114h,-0.4446266h),half4(0.1893022h,0.4673765h,-0.0168700h,-0.0511527h),half4(0.3203262h,-0.4509088h,-0.5150241h,0.0411734h),half4(-0.3050702h,0.4117584h,0.0927992h,-0.0598175h))*half4(features4)+half4x4(half4(-0.0443072h,-0.1870151h,0.2041653h,0.0741340h),half4(-0.3114981h,0.4866585h,-0.0628485h,0.4326880h),half4(1.2446284h,1.2596732h,0.8348933h,0.1473482h),half4(-0.2525832h,0.3024724h,0.5806318h,-0.3105975h))*half4(features5));\n"
"        half4 h2=max(half4(0.h),half4(0.0908907h,0.2746096h,-0.0266334h,0.1255775h)+half4x4(half4(-0.6545655h,-0.7088645h,-0.4199666h,2.2767291h),half4(-0.2067369h,0.2451428h,-0.2392437h,0.8236257h),half4(0.0703524h,0.2363381h,-0.6896908h,-0.1618573h),half4(0.2978289h,0.7309308h,-0.5536065h,0.5958329h))*half4(features0)+half4x4(half4(0.2663672h,0.1508581h,-0.0407849h,-0.7019458h),half4(0.1881966h,0.3358727h,-0.3285859h,-0.6024021h),half4(-0.0913015h,-0.1369651h,0.2767693h,0.1195202h),half4(-0.3690773h,-0.1005441h,-0.3115448h,0.4115716h))*half4(features1)+half4x4(half4(0.4504120h,-0.9660242h,-0.3976298h,0.5486685h),half4(-0.0604608h,0.5518737h,-0.4635111h,0.7099532h),half4(0.4881847h,0.1245832h,-0.2990262h,0.0738477h),half4(0.0898448h,-0.3431474h,0.1440288h,0.1477241h))*half4(features2)+half4x4(half4(0.8691428h,-0.6779722h,-0.0629647h,-0.1098380h),half4(-0.1842589h,0.9140418h,-0.0427020h,0.3919517h),half4(-0.4359355h,-0.4066748h,0.3374128h,0.2125938h),half4(-0.1927232h,0.6282528h,-0.2512100h,0.3358205h))*half4(features3)+half4x4(half4(-0.1325331h,0.3608505h,0.0601718h,-0.4761548h),half4(0.4125320h,0.1808591h,-0.2175452h,-0.5798810h),half4(-0.2397612h,-0.2624581h,-0.1249269h,-0.3708538h),half4(-0.1353592h,-0.0418512h,-0.1487184h,-0.0789908h))*half4(features4)+half4x4(half4(0.0425205h,0.0603422h,0.3357612h,-0.0215995h),half4(0.3719773h,0.7708151h,-0.7813989h,-0.7846406h),half4(0.3912958h,0.2606605h,-0.5845559h,0.2050731h),half4(0.3808395h,-0.1519723h,0.1387419h,-0.3265764h))*half4(features5));\n"
"        half4 h3=max(half4(0.h),half4(0.0401675h,0.3653904h,0.2730475h,0.3690419h)+half4x4(half4(-0.4328153h,-0.2426887h,1.3306952h,1.3500655h),half4(0.1126314h,-0.9232625h,-0.0967217h,0.3660083h),half4(0.3233538h,0.0162434h,-0.4901843h,0.3153981h),half4(-0.0457343h,-0.5078899h,-0.9310317h,-0.6243640h))*half4(features0)+half4x4(half4(0.3125939h,-0.0004002h,0.1133660h,0.1468647h),half4(-0.1191953h,-0.0111374h,0.1220887h,-0.1398754h),half4(-0.1211022h,-0.0791896h,-0.1274323h,0.1146629h),half4(-0.0753236h,0.3431853h,-0.4260978h,0.2387904h))*half4(features1)+half4x4(half4(-0.0527914h,-1.0195371h,0.2082095h,0.0084321h),half4(-0.2196172h,-0.5931801h,0.2163566h,0.1812974h),half4(-0.5023742h,-0.4465346h,0.0992770h,-0.5529900h),half4(-0.4609941h,0.2769720h,-0.5375592h,0.0476921h))*half4(features2)+half4x4(half4(-0.4657017h,-0.7365674h,1.2272556h,0.3443822h),half4(-0.0697443h,-0.7553626h,0.8949373h,-0.1356946h),half4(0.4914503h,0.2911192h,-0.6244794h,0.2633547h),half4(-0.5910150h,0.1332817h,-0.4458759h,0.6532949h))*half4(features3)+half4x4(half4(-0.3454310h,-0.0146961h,0.2118177h,0.0329885h),half4(-0.6095440h,-0.0133073h,0.1160141h,0.2839131h),half4(-0.2109315h,0.0310025h,-0.5136294h,0.0142104h),half4(-0.5757408h,0.3918626h,-0.4263379h,-0.1090970h))*half4(features4)+half4x4(half4(-0.4471695h,-0.0564547h,0.4786242h,-0.0296126h),half4(-0.1479141h,-0.0666442h,0.3242879h,-0.6834342h),half4(-0.1140089h,1.1580476h,0.3252098h,-1.8483520h),half4(0.0365530h,0.0346494h,-0.7006013h,0.3565926h))*half4(features5));\n"
"        float z0=0.2863415f+float(dot(h0,half4(0.9694636h,0.2543666h,0.3048749h,0.0215368h)))+float(dot(h1,half4(-0.5049691h,0.4096218h,0.4464864h,-0.1627240h)))+float(dot(h2,half4(0.2407650h,0.0343515h,0.4005702h,-0.8606835h)))+float(dot(h3,half4(0.2513430h,0.2811452h,0.9668914h,-0.5676160h)));\n"
"        float z1=0.2164268f+float(dot(h0,half4(-0.5152563h,0.0408923h,0.2176559h,0.1629234h)))+float(dot(h1,half4(0.6474830h,-0.2770692h,-0.4039438h,-0.4617473h)))+float(dot(h2,half4(-0.0344531h,0.0992248h,-0.1097586h,0.5237419h)))+float(dot(h3,half4(0.1123474h,-0.5208394h,-0.8420539h,-0.0215564h)));\n"
"        float z2=0.2374012f+float(dot(h0,half4(-0.4299111h,-0.1677363h,-0.3932629h,0.2567988h)))+float(dot(h1,half4(0.6093355h,-0.0414921h,-0.3395102h,0.3948379h)))+float(dot(h2,half4(0.1985453h,-0.3460733h,0.2784300h,0.3894994h)))+float(dot(h3,half4(0.2665145h,-0.5699459h,-0.6900595h,0.1001851h)));\n"
"        float3 logits=float3(z0,z1,z2);\n"
"        float3 coeffs=exp(logits-max(z0,max(z1,z2)));\n"
"        coeffs/=dot(coeffs,float3(1.f));\n"
"        float3 neural=coeffs.x*value+coeffs.y*a+coeffs.z*b;\n"
"        float hueGuard=1.f-smoothstep(.025f,.09f,predHue);\n"
"        float3 change=neural-value;\n"
"        float hueChange=length(change-smaa_luma(change));\n"
"        float trust=(1.f-staticGuard)*(1.f-hueGuard*smoothstep(.016f,.070f,hueChange));\n"
"        trust*=(parallax?.66f:1.f)*smoothstep(1.65f,3.8f,speed);\n"
"        trust*=support*smoothstep(0.f,.025f,abs(camera[0].z-.21f));\n"
"        trust*=layerTrust;\n"
"        trust*=1.f-smoothstep(.026f,.085f,hueChange);\n"
"        value=mix(value,neural,trust);\n"
"\n"
"    } while(false);\n"
// LV_HYBRID_END
// LV_INTERIOR_BEGIN
"    // The visibility blend can still choose the background inside a narrow\n"
"    // foreground. At a midpoint the two source edges bracket the true edge.\n"
"    // Probe only for ownership. Never copy a neighbour's colour.\n"
"    if((options&4u) && camera[0].w<.5f && camera[3].y<.5f && abs(t-.5f)<.001f &&\n"
"       !((options&2u) && max(dc.x,dc.y)<dims.y*.065f)){\n"
"        constexpr sampler gate(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float3 a=prevTex.sample(gate,uv).rgb,b=currTex.sample(gate,uv).rgb;\n"
"        float3 mid=.5f*(a+b);\n"
"        float3 axis=a-b;\n"
"        axis-=smaa_luma(axis);\n"
"        float3 error=value-mid;\n"
"        float lift=abs(smaa_luma(error));\n"
"        error-=smaa_luma(error);\n"
"        float span=length(axis), miss=length(error);\n"
"        bool crossing=span>.135f;\n"
"        bool inside=span<.055f && miss>.105f && miss>lift && abs(smaa_luma(a-b))<.125f;\n"
"        float radius=clamp(dims.y*.0056f,4.f,9.f);\n"
"        float2 margin=(radius+1.f)/dims;\n"
"        if((crossing || inside) && all(uv>margin) && all(uv<1.f-margin)){\n"
"            float2 mask=uiMask.sample(gate,uv).rg;\n"
"            // Respect the same 1.5 pixel HUD fringe as the main warp.\n"
"            for(int i=0;i<4;i++){\n"
"                float2 d=float2(i==0?-1.f:i==1?1.f:0.f,i==2?-1.f:i==3?1.f:0.f);\n"
"                mask=max(mask,uiMask.sample(gate,uv+d*1.5f/dims).rg);\n"
"            }\n"
"            if(max(mask.x,mask.y)<.06f){\n"
"                // Opponent colour suppresses texture changes on a surface.\n"
"                // A crossing needs a common colour on each side in BOTH\n"
"                // frames. A single moving texture edge is insufficient.\n"
"                float2 normal=float2(0.f);\n"
"                float best=0.f, boundary=0.f;\n"
"                float2 probe=radius/dims;\n"
"                float3 dir=axis/max(.0001f,span*span);\n"
"                for(int k=0;k<2;k++){\n"
"                    float2 d=k==0?float2(probe.x,0.f):float2(0.f,probe.y);\n"
"                    float3 l=prevTex.sample(gate,uv-d).rgb-mid;\n"
"                    float3 r=prevTex.sample(gate,uv+d).rgb-mid;\n"
"                    float3 u=currTex.sample(gate,uv-d).rgb-mid;\n"
"                    float3 v=currTex.sample(gate,uv+d).rgb-mid;\n"
"                    l-=smaa_luma(l);r-=smaa_luma(r);\n"
"                    u-=smaa_luma(u);v-=smaa_luma(v);\n"
"                    float support;\n"
"                    if(crossing){\n"
"                        float lo=dot(l,dir),hi=dot(r,dir);\n"
"                        float left=dot(u,dir),right=dot(v,dir);\n"
"                        support=max(min(min(lo,left),-max(hi,right)),\n"
"                                    min(min(hi,right),-max(lo,left)));\n"
"                    }else{\n"
"                        support=.5f-5.f*max(max(length(l),length(r)),max(length(u),length(v)));\n"
"                        // Require a neighbouring transition towards the\n"
"                        // suspect colour. Accept one-sided evidence only\n"
"                        // for a strong chroma change with little luma drift.\n"
"                        float la=dot(l,error),lb=dot(u,error);\n"
"                        float ra=dot(r,error),rb=dot(v,error);\n"
"                        float both=max(min(la,lb),min(ra,rb));\n"
"                        float either=max(max(la,lb),max(ra,rb));\n"
"                        float bleed=mix(both,either,smoothstep(.08f,.18f,miss-2.f*lift));\n"
"                        boundary=max(boundary,bleed/max(.0001f,miss*miss));\n"
"                    }\n"
"                    if(support>best){best=support;normal=d;}\n"
"                }\n"
"                if(best>.18f){\n"
"                    float confidence=smoothstep(.18f,.39f,best);\n"
"                    if(crossing){\n"
"                        // Symmetric coverage estimates which original is\n"
"                        // deeper inside its layer. Ambiguous ties abstain.\n"
"                        float votes=0.f;\n"
"                        for(int k=0;k<4;k++){\n"
"                            float2 d=normal*(k<2?.33f:.67f)*(k%2?1.f:-1.f);\n"
"                            float3 x=prevTex.sample(gate,uv+d).rgb-mid;\n"
"                            float3 y=currTex.sample(gate,uv+d).rgb-mid;\n"
"                            votes+=clamp(dot(x-smaa_luma(x),dir),-.5f,.5f)\n"
"                                  +clamp(dot(y-smaa_luma(y),dir),-.5f,.5f);\n"
"                        }\n"
"                        float side=sign(votes);\n"
"                        float wrong=.5f-side*dot(error,dir);\n"
"                        confidence*=smoothstep(.40f,1.35f,abs(votes))*smoothstep(.22f,.70f,wrong);\n"
"                        value=mix(value,side>0.f?a:b,.78f*confidence);\n"
"                    }else{\n"
"                        confidence*=smoothstep(.20f,.68f,boundary)*smoothstep(0.f,.08f,miss-lift);\n"
"                        value=mix(value,mid,.82f*confidence*smoothstep(.105f,.215f,miss));\n"
"                    }\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
// LV_INTERIOR_END
// LV_RESOLVE_BEGIN
"    // When local flow is not reciprocal keep the endpoints in their own\n"
"    // colour range. Test a neighbourhood so coincidental point matches\n"
"    // on a moving surface do not freeze repeated textures.\n"
"    if((options&4u) && camera[0].w<.5f && camera[0].z<.38f && !center){\n"
"        constexpr sampler lc(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float3 a=prevTex.sample(lc,uv).rgb,b=currTex.sample(lc,uv).rgb;\n"
"        float3 mid=mix(a,b,t);\n"
"        float err=length(value-mid);\n"
"        if(err>.025f){\n"
"            float2 f=fwdFlow.sample(lc,uv).xy;\n"
"            float2 r=bwdFlow.sample(lc,uv).xy;\n"
"            float span=length(f)+length(r);\n"
"            // A motion vector is valid when the opposite field returns to its origin.\n"
"            float2 du=1.f/camera[2].zw;\n"
"            float2 back=bwdFlow.sample(lc,uv+f*du).xy;\n"
"            float2 forth=fwdFlow.sample(lc,uv+r*du).xy;\n"
"            float mismatch=min(length(f+back),length(r+forth));\n"
"            float uncertain=smoothstep(.30f,.84f,mismatch/(.18f+span));\n"
"            float still=1.f-smoothstep(.08f,.8f,span);\n"
"            float reversible=max(still,uncertain);\n"
"            float tiny=1.f-smoothstep(.045f,.20f,length(a-b));\n"
"            float weight=(1.f-camera[5].z)*max(still,reversible*(.34f+.64f*tiny))*(1.f-smoothstep(.10f,.38f,camera[0].z));\n"
"            // Do not split a crisp moving contour between two distant endpoints.\n"
"            weight*=1.f-smoothstep(.18f,.48f,length(a-b));\n"
"            value=mix(value,mid,min(weight,.118f/err));\n"
"        }\n"
"    }\n"
"    float brakeWeight=0.f;\n"
"    if((options&1u) && camera[3].w>0.f){\n"
"        constexpr sampler endSample(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float2 velocity=fwdFlow.sample(endSample,uv).xy;\n"
"        float2 pan=camera[0].xy;\n"
"        float parallel=dot(velocity,pan)/max(.001f,dot(pan,pan));\n"
"        float2 reverse=-bwdFlow.sample(endSample,uv).xy;\n"
"        float spread=min(length(velocity-pan),length(reverse-pan))/max(1.f,length(pan));\n"
"        float influence=smoothstep(.12f,.62f,parallel)*(1.f-smoothstep(.45f,1.f,spread));\n"
"        brakeWeight=camera[3].w*influence*.74f*smoothstep(.26f,.49f,t);\n"
"        value=mix(value,currTex.sample(endSample,uv).rgb,brakeWeight);\n"
"    }\n"
"    // Reticles are fixed in display space. A pan projects each stroke\n"
"    // twice. Resolve a covered sample from the opposite original and\n"
"    // put the stationary ink back only at its measured coordinates.\n"
"    if((options&1u) && camera[0].w<.5f && camera[0].z>.22f && brakeWeight<.2f && length(camera[0].xy)>1.5f){\n"
"        constexpr sampler tap(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float2 grid=camera[2].zw;\n"
"        float2 point=(uv-.5f)*grid;\n"
"        float2 delta=camera[0].xy;\n"
"        float radius=.5f*grid.x;\n"
"        for(int iter=0;iter<2;iter++){\n"
"            float2 at=point-(1.f-t)*delta;\n"
"            delta=camera[0].xy+similarity(at,camera[1].xy)+cameraLens(at/radius,camera[0].xy,camera[1].zw,radius);\n"
"        }\n"
"        float2 n=point/radius;\n"
"        float2 lens=camera[1].zw;\n"
"        float2 acc=similarity(delta,camera[1].xy)+(delta*dot(n,lens)+n*dot(delta,lens))/radius;\n"
"        float2 change=camera[4].xy+similarity(point,camera[4].zw)+n*dot(n,camera[5].xy);\n"
"        float2 arc=.5f*t*(1.f-t)*(acc-change);\n"
"        float2 p=uv+(arc+t*delta)/grid, q=uv+(arc-(1.f-t)*delta)/grid;\n"
"        float2 nearest=min(abs(p-.5f)*dims,abs(q-.5f)*dims);\n"
"        // The unwarped background can agree perfectly in both frames\n"
"        // while a narrow moving object passes through this location.\n"
"        // Confirm that both projected samples contradict the stationary\n"
"        // match in the same direction. Avoid frame edges and cuts.\n"
"        if(all(min(p,q)>.001f) && all(max(p,q)<.999f) && camera[0].z>.22f){\n"
"            float3 u=prevTex.sample(tap,p).rgb, v=currTex.sample(tap,q).rgb;\n"
"            float3 candidate=mix(u,v,t);\n"
"            float err=abs(smaa_luma(candidate-value));\n"
"            if(err>.020f && length(u-v)<.38f){\n"
"                float3 a=prevTex.sample(tap,uv).rgb,b=currTex.sample(tap,uv).rgb;\n"
"                float2 y=float2(smaa_luma(a),smaa_luma(b));\n"
"                float fit=smoothstep(.22f,.34f,camera[0].z);\n"
"                float agreement=1.f-smoothstep(.16f,.38f,length(u-v));\n"
"                float background=1.f-smoothstep(.025f,.105f,length(a-b));\n"
"                float trust=fit*agreement*background;\n"
"                if(trust>0.f){\n"
"                    // Require a stationary, locally featureless background.\n"
"                    // Exclude textured foreground and anchored UI strokes.\n"
"                    float2 z=2.3f/dims;\n"
"                    float variance=0.f;\n"
"                    for(int i=0;i<4;i++){\n"
"                        float2 d=float2(i<2?z.x:-z.x,i%2==0?z.y:-z.y);\n"
"                        float2 l=float2(smaa_luma(prevTex.sample(tap,uv+d).rgb),smaa_luma(currTex.sample(tap,uv+d).rgb));\n"
"                        variance+=dot(l-y,l-y);\n"
"                    }\n"
"                    trust*=1.f-smoothstep(.002f,.021f,variance);\n"
"                    float2 blocker=float2(uiMask.sample(tap,p).g,uiMask.sample(tap,q).g);\n"
"                    trust*=1.f-smoothstep(.20f,.52f,max(blocker.x,blocker.y));\n"
"                    if((options&2u) && max(dc.x,dc.y)<dims.y*.046f)\n"
"                        trust*=1.f-fgInk(prevTex,currTex,uv,dims);\n"
"                    if((options&4u) && camera[3].z>=2.f && camera[0].z>.43f && camera[2].x<.14f){\n"
"                        float local=shortField.sample(tap,uv).z;\n"
"                        float near=max(shortField.sample(tap,p).z,shortField.sample(tap,q).z);\n"
"                        float conflict=lvMaterial(candidate-mix(a,b,t));\n"
"                        if(local>.08f || near>.12f || conflict>.057f+.5f*lvMaterial(a-b))trust=0.f;\n"
"                    }\n"
"                    trust*=1.f-smoothstep(.03f,.20f,uiMask.sample(tap,uv).g);\n"
"                    value=mix(value,candidate,trust);\n"
"                }\n"
"            }\n"
"        }\n"
"        if((options&2u) && camera[0].z>.38f && (max(nearest.x,nearest.y)<dims.y*.049f || max(dc.x,dc.y)<dims.y*.046f)){\n"
"            float3 a=prevTex.sample(tap,p).rgb,b=currTex.sample(tap,q).rgb;\n"
"            float3 c=prevTex.sample(tap,uv).rgb,d=currTex.sample(tap,uv).rgb;\n"
"            float fixed=fgFixedPatch(prevTex,currTex,uv,dims);\n"
"            float ink=max(fixed,fgInk(prevTex,currTex,uv,dims));\n"
"            float left=max(fgFixedPatch(prevTex,currTex,p,dims),fgInk(prevTex,currTex,p,dims));\n"
"            float right=max(fgFixedPatch(prevTex,currTex,q,dims),fgInk(prevTex,currTex,q,dims));\n"
"            float3 recovered=mix(a,b,t);\n"
"            float coverage=max(left,right);\n"
"            float clean=1.f-smoothstep(.055f,.16f,length(a-b));\n"
"            float2 localMotion=fwdFlow.sample(tap,q).xy;\n"
"            float aligned=1.f-smoothstep(1.5f,4.f,length(localMotion-delta));\n"
"            float confidence=clean*aligned*smoothstep(.38f,.62f,camera[0].z);\n"
"            float flat=1.f-smoothstep(.05f,.24f,length(lens)/max(.001f,length(delta)));\n"
"            confidence*=max(flat,step(2.f,camera[3].x));\n"
"            recovered=mix(recovered,left>right?b:a,coverage);\n"
"            // A well supported camera fit with matching endpoints can remove a\n"
"            // faint projected stroke. Reject outliers inside moving foreground.\n"
"            float hint=max(smoothstep(.01f,.14f,max(coverage,ink)),smoothstep(.48f,.78f,camera[0].z)*aligned);\n"
"            float valid=max(confidence*hint,abs(left-right));\n"
"            float3 screen=mix(c,d,t);\n"
"            if((options&4u) && camera[3].z>=2.f &&\n"
"               (shortField.sample(tap,uv).z>.12f || lvOccluded(prevTex,currTex,uv,p-q,c,d,recovered)))valid=0.f;\n"
"            // The projected neighborhood may contain an edge of the player.\n"
"            // Accept reticle restoration only inside this material or where\n"
"            // the two original colours disagree about the layer.\n"
"            if((options&4u) && camera[3].z>=2.f && lvMaterial(c-d)<.095f &&\n"
"               lvMaterial(recovered-mix(c,d,t))>.07f && lvMaterial(value-mix(c,d,t))<.055f)valid=0.f;\n"
"            value=mix(value,recovered,valid);\n"
"            value=mix(value,screen,max(ink,min(left,right)));\n"
"        }\n"
"    }\n"
"    if(camera[0].w<.5f){\n"
"        constexpr sampler lc(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"        float3 a=prevTex.sample(lc,uv).rgb,b=currTex.sample(lc,uv).rgb;\n"
"        float g=uiMask.sample(lc,uv).g;\n"
"        if((options&4u) && camera[3].z>=2.f && g<.22f && camera[0].z>.27f)\n"
"            value=lvVisibleSurface(prevTex,currTex,shortField,uv,dims,t,lvCameraPath(uv,t,camera).xy,a,b,value);\n"
"        if(g>.04f && length(a-b)<.21f && (!center || g>.55f))value=mix(a,b,t);\n"
"        if((options&4u) && camera[3].z>=2.f && camera[0].z>.43f && camera[2].x<.14f){\n"
"            float3 anchor=mix(a,b,t);\n"
"            float leak=lvMaterial(value-anchor)-.70f*lvMaterial(a-b);\n"
"            if(leak>.052f && lvMaterial(a-b)<.09f){\n"
"                float2 speed=lvCameraPath(uv,t,camera).xy;\n"
"                float4 patch=shortField.sample(lc,uv);\n"
"                float flow=patch.z;\n"
"                if(lvOccluded(prevTex,currTex,uv,speed,a,b,value) || (flow>.42f && length(camera[1].zw)>.32f*length(camera[0].xy))){\n"
"                    float2 v=patch.xy/max(.001f,patch.z)/dims;\n"
"                    float3 l=prevTex.sample(lc,uv+t*v).rgb,r=currTex.sample(lc,uv-(1.f-t)*v).rgb;\n"
"                    float3 local=mix(l,r,t);\n"
"                    float ok=smoothstep(.15f,.58f,flow)*(1.f-smoothstep(.035f,.09f,lvMaterial(local-anchor)+lvMaterial(l-r)));\n"
"                    value=mix(value,mix(anchor,local,ok),smoothstep(.052f,.13f,leak));\n"
"                }\n"
"            }\n"
"        }\n"
"    }\n"
"    // Reject a foreign colour inside a locally continuous, slowly moving\n"
"    // surface when both flanking observations disagree with camera motion.\n"
"    if(layers && camera[0].w<.5f && camera[2].y>.5f && camera[3].z>=2.f){\n"
"        constexpr sampler fgTap(coord::normalized,address::clamp_to_edge,filter::linear);\n"
"        float3 a=prevTex.read(gid).rgb,b=currTex.read(gid).rgb;\n"
"        float3 anchor=mix(a,b,t);\n"
"        float e=length(value-anchor);\n"
"        if(e>.13f && length(a-b)<.11f && lvMaterial(a-b)<.045f){\n"
"            float2 motion=lvCameraPath(uv,t,camera).xy;\n"
"            float reverse=min(length(currTex.sample(fgTap,uv-motion).rgb-a),\n"
"                              length(prevTex.sample(fgTap,uv+motion).rgb-b));\n"
"            if(reverse>.15f){\n"
"                float extent=0.f;\n"
"                for(int j=0;j<4;j++){\n"
"                    float2 delta=float2(j==0?-4:j==1?4:0,j==2?-4:j==3?4:0)/dims;\n"
"                    extent=max(extent,max(length(prevTex.sample(fgTap,uv+delta).rgb-a),\n"
"                                          length(currTex.sample(fgTap,uv+delta).rgb-b)));\n"
"                }\n"
"                if(extent<.115f)value=mix(value,anchor,smoothstep(.13f,.24f,e));\n"
"            }\n"
"        }\n"
"    }\n"
"    outTex.write(float4(value,1.f),gid);\n"
"}\n"
"\n"
"kernel void estimate_motion_4x(texture2d<float, access::read> currTex [[texture(0)]],\n"
"                               texture2d<float, access::read> prevTex [[texture(1)]],\n"
"                               texture2d<float, access::write> outMotion [[texture(2)]],\n"
"                               uint2 gid [[thread_position_in_grid]]) {\n"
"    uint mw = outMotion.get_width(), mh = outMotion.get_height();\n"
"    if (gid.x >= mw || gid.y >= mh) return;\n"
"    int2 dims = int2(currTex.get_width(), currTex.get_height());\n"
"    int2 c = int2(gid) * 4 + int2(2);\n"
"    float patchL[9];\n"
"    int idx = 0;\n"
"    for (int py = -2; py <= 2; py += 2) {\n"
"        for (int px = -2; px <= 2; px += 2) {\n"
"            int2 sp = clamp(c + int2(px, py), int2(0), dims - 1);\n"
"            patchL[idx++] = smaa_luma(currTex.read(uint2(sp)).rgb);\n"
"        }\n"
"    }\n"
"    int2 bestOff = int2(0);\n"
"    float bestSAD=1e9f;\n"
"    for(int step=8;step>=1;step/=2){\n"
"        int2 seed=bestOff;\n"
"        for(int q=0;q<9;q++){\n"
"            if(q==0 && step!=8)continue;\n"
"            int k=(q+4)%9;\n"
"            int2 off=seed+int2(k%3-1,k/3-1)*step;\n"
"            float sad=.0008f*length(float2(off));\n"
"            for(int n=0;n<9;n++){\n"
"                int2 sp=clamp(c+off+2*int2(n%3-1,n/3-1),int2(0),dims-1);\n"
"                sad+=abs(patchL[n]-smaa_luma(prevTex.read(uint2(sp)).rgb));\n"
"            }\n"
"            if(sad<bestSAD){bestSAD=sad;bestOff=off;}\n"
"            if(bestSAD<.035f)break;\n"
"        }\n"
"        if(bestSAD<.035f)break;\n"
"    }\n"
"    float confidence=1.f-smoothstep(.12f,.72f,bestSAD);\n"
"    float2 mv=float2(bestOff);\n"
"    if(confidence>0.f && bestSAD>.035f){\n"
"        // One regularized optical flow step around the integer block match.\n"
"        // Central differences on the current patch use no extra texture reads.\n"
"        float xx=.0004f, yy=.0004f, xy=0.f;\n"
"        float2 rhs=0.f;\n"
"        for(int i=0;i<9;i++){\n"
"            int x=i%3, y=i/3;\n"
"            int l=max(0,x-1), r=min(2,x+1), u=max(0,y-1), b=min(2,y+1);\n"
"            float2 g=.5f*float2((patchL[3*y+r]-patchL[3*y+l])/float(r-l),\n"
"                                (patchL[3*b+x]-patchL[3*u+x])/float(b-u));\n"
"            int2 pos=clamp(c+bestOff+2*int2(x-1,y-1),int2(0),dims-1);\n"
"            rhs+=g*(patchL[i]-smaa_luma(prevTex.read(uint2(pos)).rgb));\n"
"            xx+=g.x*g.x; yy+=g.y*g.y; xy+=g.x*g.y;\n"
"        }\n"
"        float2 shift=(float2(yy,xx)*rhs-xy*rhs.yx)/(xx*yy-xy*xy);\n"
"        mv+=clamp(shift,-.5f,.5f);\n"
"    }\n"
"    outMotion.write(float4(mv,confidence,1.f),gid);\n"
"}\n"
"\n"
"inline float3 temporal_clamp_blend_mv(float3 curr, float3 mean, float3 sigma,\n"
"                                      float3 history, float confidence) {\n"
"    // Clip along the current-to-history ray. Including the current sample\n"
"    // preserves stationary highlights even outside the variance box.\n"
"    float3 center=rgb_to_ycocg(curr);\n"
"    float3 delta=rgb_to_ycocg(history)-center;\n"
"    float3 room=max(0.f,1.25f*sigma+sign(delta)*(mean-center));\n"
"    float3 extent=(room+1.e-5f)/max(abs(delta),float3(1.e-5f));\n"
"    float clip=min(1.f,min(extent.x,min(extent.y,extent.z)));\n"
"    return mix(curr,history,confidence*clip);\n"
"}\n"
"\n"
"// Source-grid reconstruction. History RGB is the resolved pre-sharpening\n"
"// frame. Its unused alpha plane stores the source-grid luma after edge antialiasing\n"
"// packed into the source-sized upper-left rectangle, never a generated frame.\n"
"kernel void ultra_taa_rgba_1080p(texture2d<float, access::sample> inTex [[texture(0)]],\n"
"                                 texture2d<float, access::sample> raw [[texture(4)]],\n"
"                                 constant uint &tsr [[buffer(2)]],\n"
"                                 texture2d<float, access::sample> texHist [[texture(1)]],\n"
"                                 texture2d<float, access::write> outHist [[texture(2)]],\n"
"                                 texture2d<float, access::sample> texMotion [[texture(3)]],\n"
"                                 constant LVColorParams &p [[buffer(0)]], device const float4 *scene [[buffer(1)]],\n"
"                                 uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outHist.get_width(), h = outHist.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(inTex.get_width(), inTex.get_height());\n"
"    float3 curr = float3(0.0f), m1 = float3(0.0f), m2 = float3(0.0f);\n"
"    float3 nw,ne,sw,se;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            int2 sp = clamp(int2(gid) + int2(dx, dy), int2(0), dims - 1);\n"
"            float3 s = clamp(inTex.read(uint2(sp)).rgb, 0.0f, 1.0f);\n"
"            if (dx == 0 && dy == 0) curr = s;\n"
"            if(dx==-1 && dy==-1)nw=s;\n"
"            if(dx==1 && dy==-1)ne=s;\n"
"            if(dx==-1 && dy==1)sw=s;\n"
"            if(dx==1 && dy==1)se=s;\n"
"            float3 ycc = rgb_to_ycocg(s);\n"
"            m1 += ycc;\n"
"            m2 += ycc * ycc;\n"
"        }\n"
"    }\n"
"    m1 /= 9.0f; m2 /= 9.0f;\n"
"    if (p.strongAA && m2.x-m1.x*m1.x > .0012f) {\n"
"        float a=abs(smaa_luma(nw)-smaa_luma(se)), b=abs(smaa_luma(ne)-smaa_luma(sw));\n"
"        float3 tangent=.5f*(a<b ? nw+se : ne+sw);\n"
"        float contrast=abs(smaa_luma(tangent)-smaa_luma(curr));\n"
"        float weight=.27f*smoothstep(.06f,.24f,abs(a-b))*(1.f-smoothstep(.20f,.52f,contrast));\n"
"        curr=mix(curr,tangent,weight);\n"
"    }\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
"    float2 sz=float2(dims), uv=(float2(gid)+.5f)/sz;\n"
"    float3 sigma=sqrt(max(0.f,m2-m1*m1));\n"
"    float2 mv=0.f;\n"
"    float3 history=curr;\n"
"    float trust=0.f;\n"
"    if(p.hasHistory && scene[0].w<.5f){\n"
"        float3 motion=p.strongAA ? texMotion.sample(lin,uv).xyz : float3(0.f,0.f,1.f);\n"
"        mv=motion.xy;\n"
"        float2 pos=float2(gid)+mv;\n"
"        if(all(pos>=0.f) && all(pos<=sz-1.f)){\n"
"            // Reject mixed vectors at foreground boundaries even if each\n"
"            // individual motion cell passes its own round-trip check.\n"
"            float coherence=1.f;\n"
"            if(p.strongAA)\n"
"                coherence-=smoothstep(.45f,2.f,length(mv-texMotion.sample(nearest,uv).xy));\n"
"            history=clamp(texHist.sample(lin,uv+mv/sz).rgb,0.f,1.f);\n"
"            trust=motion.z*coherence;\n"
"        }\n"
"    }\n"
"    float saved=1.f;\n"
"    float phaseDetail=0.f;\n"
"    if(tsr){\n"
"        uint2 src=uint2(raw.get_width(),raw.get_height());\n"
"        if(all(gid<src)) saved=smaa_luma(raw.read(gid).rgb);\n"
"        float2 grid=float2(src);\n"
"        // Correct spatial loss at the original sample centres. Interpolate\n"
"        // four bounded residuals instead of sharpening the complete image.\n"
"        float2 cell=uv*grid-.5f, frac=fract(cell);\n"
"        float correction=0.f;\n"
"        for(int i=0;i<4;i++){\n"
"            float2 d=float2(i&1,i>>1);\n"
"            float2 tap=(floor(cell)+d+.5f)/grid;\n"
"            float2 w=1.f-abs(frac-d);\n"
"            float err=smaa_luma(raw.sample(lin,tap).rgb-inTex.sample(lin,tap).rgb);\n"
"            correction+=w.x*w.y*clamp(err,-.14f,.14f);\n"
"        }\n"
"        // Resolve current detail before blending. A static source residual\n"
"        // must not be added again to previously corrected history.\n"
"        float diag=abs(abs(smaa_luma(nw-se))-abs(smaa_luma(ne-sw)));\n"
"        float edge=smoothstep(.035f,.15f,diag)*smoothstep(.025f,.09f,sigma.x);\n"
"        float gain=1.f-.93f*edge;\n"
"        float limit=min(.10f,1.35f*sigma.x+.006f);\n"
"        float detail=clamp(correction*gain,-limit,limit);\n"
"        curr=clamp(curr+detail,0.f,1.f);\n"
"        if(trust>0.f){\n"
"            // A different source phase can supply a sample between current\n"
"            // texels. Compare it at its actual position, not at the output pixel.\n"
"            float2 hit=(uv+mv/sz)*grid;\n"
"            float2 offset=floor(hit)+.5f-hit;\n"
"            float2 nowUV=uv+offset/grid;\n"
"            float2 phase=mv*grid/sz;\n"
"            float novelty=smoothstep(.05f,.32f,length(phase-round(phase)));\n"
"            float footprint=max(0.f,1.f-2.2f*dot(offset,offset));\n"
"            if(novelty*footprint>0.f && all(nowUV>=0.f) && all(nowUV<=1.f) && all(hit<sz)){\n"
"                float sampleY=texHist.read(min(uint2(hit),src-1u)).a;\n"
"                float residual=sampleY-smaa_luma(inTex.sample(lin,nowUV).rgb);\n"
"                float diff=gain*residual-detail;\n"
"                float support=1.f-smoothstep(.025f,.085f,abs(diff));\n"
"                phaseDetail=.55f*novelty*footprint*support*clamp(diff,-limit,limit);\n"
"            }\n"
"        }\n"
"    }\n"
"    // Both history planes must pass the same color and visibility checks.\n"
"    float3 d=abs(rgb_to_ycocg(history-curr));\n"
"    float error=max(d.x,1.4f*max(d.y,d.z));\n"
"    float threshold=.032f+min(.055f,.65f*sigma.x);\n"
"    trust*=1.f-smoothstep(.008f,threshold,error);\n"
"    float alpha=p.strongAA ? .53f : .24f;\n"
"    float3 res=temporal_clamp_blend_mv(curr,m1,sigma,history,alpha*trust);\n"
"    res=clamp(res+trust*phaseDetail,0.f,1.f);\n"
"    outHist.write(float4(res, saved), gid);\n"
"}\n"
"\n"
"kernel void ultra_rcas_grade_1080p(texture2d<float, access::read> inStab [[texture(0)]],\n"
"                                   texture2d<float, access::write> outFrame [[texture(1)]],\n"
"                                   constant LVColorParams &p [[buffer(0)]],\n"
"                                   uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outFrame.get_width(), h = outFrame.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(inStab.get_width(), inStab.get_height());\n"
"    int2 pos = int2(gid);\n"
"    float3 c = inStab.read(uint2(pos)).rgb;\n"
"    float3 n = inStab.read(uint2(clamp(pos + int2( 0,-1), int2(0), dims - 1))).rgb;\n"
"    float3 s = inStab.read(uint2(clamp(pos + int2( 0, 1), int2(0), dims - 1))).rgb;\n"
"    float3 e = inStab.read(uint2(clamp(pos + int2( 1, 0), int2(0), dims - 1))).rgb;\n"
"    float3 we = inStab.read(uint2(clamp(pos + int2(-1, 0), int2(0), dims - 1))).rgb;\n"
"    // FidelityFX-style RCAS: contrast-limited sharpening without white halos.\n"
"    float3 mn4 = min(min(n, s), min(e, we));\n"
"    float3 mx4 = max(max(n, s), max(e, we));\n"
"    float3 mn = min(mn4, c);\n"
"    float3 mx = max(mx4, c);\n"
"    float3 hitMin = mn / max(4.0f * mx4, float3(1e-5f));\n"
"    float3 hitMax = (1.0f - mx) / min(4.0f * mn4 - 4.0f, float3(-1e-5f));\n"
"    float3 lobeRGB = max(-hitMin, hitMax);\n"
"    float lobe = clamp(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), p.strongAA ? -0.22f : -0.18f, 0.0f);\n"
"    float contrast = max(mx.r - mn.r, max(mx.g - mn.g, mx.b - mn.b));\n"
"    float baseSharp = p.strongAA ? 0.26f : 0.18f;\n"
"    float rcasSharpness = baseSharp * (1.0f - smoothstep(0.30f, 0.72f, contrast));\n"
"    float wTap = lobe * rcasSharpness;\n"
"    float3 sharpened = clamp((c + wTap * (n + s + e + we)) / (1.0f + 4.0f * wTap), 0.0f, 1.0f);\n"
"    if (p.oledColors) sharpened = apply_oled_grade(sharpened);\n"
"    outFrame.write(float4(sharpened, 1.0f), gid);\n"
"}\n"
"\n"
"inline float3 apply_triangular_dither(float3 rgb, uint2 gid, constant LVPresentParams &p) {\n"
"    if (p.ditherAmp <= 0.0f) return clamp(rgb, 0.0f, 1.0f);\n"
"    float n0 = ign_noise(gid, p.framePhase);\n"
"    float n1 = ign_noise(gid + uint2(17u, 31u), p.framePhase + 7.0f);\n"
"    return clamp(rgb + (n0 + n1 - 1.0f) * p.ditherAmp, 0.0f, 1.0f);\n"
"}\n"
"\n"
"kernel void present_1080p(texture2d<float, access::sample> src1080 [[texture(0)]],\n"
"                          texture2d<float, access::write> dst [[texture(1)]],\n"
"                          constant LVPresentParams &p [[buffer(0)]],\n"
"                          uint2 gid [[thread_position_in_grid]]) {\n"
"    uint dw = dst.get_width(), dh = dst.get_height();\n"
"    if (gid.x >= dw || gid.y >= dh) return;\n"
"    uint4 rect = uint4(p.rect[0], p.rect[1], p.rect[2], p.rect[3]);\n"
"    if (gid.x < rect.x || gid.x >= rect.x + rect.z || gid.y < rect.y || gid.y >= rect.y + rect.w) {\n"
"        dst.write(float4(0, 0, 0, 1), gid);\n"
"        return;\n"
"    }\n"
"    uint2 local = gid - rect.xy;\n"
"    uint sw = src1080.get_width(), sh = src1080.get_height();\n"
"    if (rect.z == sw && rect.w == sh) {\n"
"        float3 c = apply_triangular_dither(src1080.read(local).rgb, gid, p);\n"
"        dst.write(float4(c, 1.0f), gid);\n"
"        return;\n"
"    }\n"
"    constexpr sampler px(coord::pixel, address::clamp_to_edge, filter::linear);\n"
"    float2 ratio=float2(sw,sh)/float2(rect.zw);\n"
"    float2 center=(float2(local)+.5f)*ratio;\n"
"    if (rect.z < sw || rect.w < sh) {\n"
"        // Integrate the output footprint on a 2x2 grid. Fade in as the\n"
"        // downscale grows, leaving the 1:1 branch above pixel-exact.\n"
"        float2 r=.25f*min(ratio,4.f)*smoothstep(float2(1.f),float2(1.7f),ratio);\n"
"        float3 rgb;\n"
"        if(max(r.x,r.y)<.01f) rgb=src1080.sample(px,center).rgb;\n"
"        else {\n"
"            float2 q=float2(r.x,-r.y);\n"
"            rgb=.25f*(src1080.sample(px,center-r).rgb+src1080.sample(px,center+r).rgb+\n"
"                       src1080.sample(px,center-q).rgb+src1080.sample(px,center+q).rgb);\n"
"        }\n"
"        dst.write(float4(apply_triangular_dither(rgb,gid,p),1.f),gid);\n"
"        return;\n"
"    }\n"
"    // Separable Catmull-Rom. Collapse the two positive taps into one\n"
"    // bilinear lookup per axis. The side lobes remain independent.\n"
"    float2 base=floor(center-.5f)+.5f, f=center-base;\n"
"    float2 w0=-.5f*f*(1.f-f)*(1.f-f);\n"
"    float2 w3=-.5f*f*f*(1.f-f);\n"
"    float2 w2=f*(.5f+f*(2.f-1.5f*f));\n"
"    float2 inner=1.f-w0-w3;\n"
"    float2 at=base+w2/inner;\n"
"    float3 xs=float3(base.x-1.f,at.x,base.x+2.f);\n"
"    float3 ys=float3(base.y-1.f,at.y,base.y+2.f);\n"
"    float3 wx=float3(w0.x,inner.x,w3.x), wy=float3(w0.y,inner.y,w3.y);\n"
"    float3 sum=0.f;\n"
"    float3 lo=1.f,hi=0.f;\n"
"    for(int y=0;y<3;y++)for(int x=0;x<3;x++){\n"
"        float3 rgb=src1080.sample(px,float2(xs[x],ys[y])).rgb;\n"
"        sum+=rgb*(wx[x]*wy[y]);\n"
"        lo=min(lo,rgb);\n"
"        hi=max(hi,rgb);\n"
"    }\n"
"    dst.write(float4(apply_triangular_dither(clamp(sum,lo,hi),gid,p),1.f),gid);\n"
"}\n";

@interface LVImage : NSObject
@property(nonatomic) BOOL hasMidpoint;
@property(strong) id pixels;
@property uint64_t pts, seq;
@property double arrival, spacing, delayBudget;
@property BOOL synthetic;
@property(strong) id<MTLBuffer> scene;
@property NSUInteger generation;
@end
@implementation LVImage
@end

@implementation LVScreen {
    CAMetalLayer *_surface;
    id<MTLDevice> _device;
    id<MTLCommandQueue> _commands;
    CVMetalTextureCacheRef _texCache;
    CGColorSpaceRef _colorSRGB;
    dispatch_queue_t _work;
    double _lastStatsCalc;

    id<MTLComputePipelineState> _psoNV12ToRGBA;
    id<MTLComputePipelineState> _psoRGBAToRGBA;
    id<MTLComputePipelineState> _psoFGLumaDown2RGBA;
    id<MTLComputePipelineState> _psoFGLumaDown2;
    id<MTLComputePipelineState> _psoFGFlowCoarse;
    id<MTLComputePipelineState> _psoFGFlowRefine;
    id<MTLComputePipelineState> _psoFGFlowRefineHalf;
    id<MTLComputePipelineState> _psoFGFlowMedian;
    id<MTLComputePipelineState> _psoFGFlowBilateral;
    id<MTLComputePipelineState> _psoFGVeyraRefine;
    id<MTLComputePipelineState> _psoFGVeyraFill;
    id<MTLComputePipelineState> _psoFGUiMask;
    id<MTLComputePipelineState> _psoRigid, _psoSurface, _psoEdgeRecovery, _psoFGWarp, _psoShortMotion, _psoLayerRefine;
    id<MTLTexture> _fgShort, _fgLayer, _fgRigid, _fgSurface;
    id<MTLComputePipelineState> _psoPrecleanY;
    id<MTLComputePipelineState> _psoPrecleanUV;
    id<MTLComputePipelineState> _psoSMAAEdges;
    id<MTLComputePipelineState> _psoSMAAWeights;
    id<MTLComputePipelineState> _psoSMAABlend;
    id<MTLComputePipelineState> _psoMotion4x;
    id<MTLComputePipelineState> _psoUltraTAARGBA;
    id<MTLComputePipelineState> _psoUltraRCAS;
    id<MTLComputePipelineState> _psoPresent;

    id<MTLTexture> _nativeTex;
    id<MTLTexture> _frame1080;
    id<MTLTexture> _ultraY, _ultraUV, _ultra1080;
    id<MTLTexture> _smaaSrcTex, _smaaEdgesTex, _smaaWeightsTex;
    id<MTLTexture> _motionTex;
    id<MTLTexture> _historyTex[2];

    // FrameGen 3.0, motion estimated at source resolution.
    id<MTLTexture> _fgTex[2];
    id<MTLTexture> _fgLuma[2][5];
    id<MTLTexture> _fgFlowFwd[5];
    id<MTLTexture> _fgFlowBwd[5];
    id<MTLTexture> _fgFlowTmp[5];
    id<MTLTexture> _fgUiMask[2];
    id<MTLTexture> _fgRefinedTex, _fgEdgeScratch;
    id<MTLTexture> _fgMidTex;
    int _fgIdx;
    int _fgMaskIdx;
    BOOL _fgHasPrev;
    id _lazySource;
    int _fgWidth, _fgHeight;
    LVVideoSR *_sr;
    BOOL _usedSR, _priorSR, _priorTSR, _historyAA;
    int _historyW, _historyH;
    OSType _historyFormat;
    id<MTLBuffer> _priorCamera;
    double _priorDuration;
    LVCadence _clock;
    LVPresentationDelay _delay;
    NSUInteger _yielded;
    unsigned _qhdPressure;
    BOOL _capFG1080;
    uint64_t _prevSeq;
    int _srcWidth, _srcHeight;
    OSType _srcFormat;
    BOOL _prevAA, _prevOLED, _maskValid, _prevSR;
    double _lastArrival, _lastShown, _firstShown;
    id<MTLComputePipelineState> _psoCamera, _psoMotionAA;
    NSUInteger _generated, _real, _late, _cuts, _replaced, _notPresented, _noSurface;
    NSUInteger _latencyBins[1001]; // half milliseconds, 500+ folded into last bin
    NSUInteger _gaps, _shortGaps, _stepBins[201], _startupDrops;
    NSMutableArray<NSNumber *> *_isGenerated;
    uint64_t _fgPrevPts;
    NSUInteger _fgPrevGen;

    int _ultraOutW, _ultraOutH;
    NSUInteger _historyIdx;
    BOOL _historyValid;
    uint64_t _historySeq;
    float _framePhase;

    // MetalFX Spatial (input -> 1080p or 1440p Retina)
    id<MTLFXSpatialScaler> _spatial;
    id<MTLTexture> _spatialIn, _spatialOut;
    MTLPixelFormat _spatialFmt;

    // Queueing & metrics
    dispatch_semaphore_t _inFlight;
    LVImage *_pending, *_nextPending;
    BOOL _busy;
    NSUInteger _skipped, _lastGeneration;
    NSInteger _lastMode;

    double _warmupMs;
    NSMutableArray<NSNumber *> *_times;
    NSMutableArray<NSNumber *> *_presentTimes;

    // Latest snapshot fields (protected by @synchronized(self))
    NSInteger _snapMode;
    NSString *_snapAlgo;
    int _snapInW, _snapInH, _snapOutW, _snapOutH, _snapDrawW, _snapDrawH;
    double _snapWarmupMs, _snapFps, _snapP50, _snapP95;
    NSUInteger _snapSkipped, _snapCount;
}

@synthesize mode=_mode, oledColors=_oledColors, smaaEnabled=_smaaEnabled, frameGenEnabled=_frameGenEnabled, generation=_generation;

+ (NSArray<NSString *> *)modeNames {
    return @[
        LVL(@"Original", @"Оригинал"),
        @"Ultra M4"
    ];
}

+ (NSString *)modeTitle:(NSInteger)mode {
    NSArray *names = [self modeNames];
    if (mode < 0 || mode >= (NSInteger)names.count) mode = LVUpscaleModeUltraM4;
    return [NSString stringWithFormat:@"%ld · %@", (long)(mode + 1), names[mode]];
}

+ (NSString *)modeSubtitle:(NSInteger)mode oled:(BOOL)oled smaa:(BOOL)smaa {
    return [self modeSubtitle:mode oled:oled smaa:smaa frameGen:NO];
}

+ (NSString *)modeSubtitle:(NSInteger)mode oled:(BOOL)oled smaa:(BOOL)smaa frameGen:(BOOL)frameGen {
    NSString *base;
    switch (mode) {
        case LVUpscaleModeNative:
            base = LVL(@"Original resolution without upscaling", @"Исходное разрешение без улучшений");
            break;
        case LVUpscaleModeUltraM4:
        default:
            base = smaa
                ? @"16-bit + De-band + TAA + SMAA + MetalFX + RCAS"
                : @"16-bit + De-band + MetalFX Spatial + RCAS";
            break;
    }
    if (oled) base = [base stringByAppendingString:LVL(@" · OLED Colors", @" · OLED Цвета")];
    if (frameGen) base = [base stringByAppendingString:@" · FrameGen 3.0 Hybrid Auto"];
    return base;
}

- (id<MTLComputePipelineState>)makePSO:(id<MTLLibrary>)lib name:(NSString *)name {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) { NSLog(@"Missing Metal function %@", name); return nil; }
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [_device newComputePipelineStateWithFunction:fn error:&err];
    if (err) NSLog(@"PSO %@ error: %@", name, err);
    return pso;
}

- (id<MTLTexture>)makeTex:(int)w height:(int)h format:(MTLPixelFormat)fmt usage:(MTLTextureUsage)usage {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    return [_device newTextureWithDescriptor:d];
}

- (instancetype)initWithFrame:(NSRect)rect {
    if ((self = [super initWithFrame:rect])) {
        _work = dispatch_queue_create("LiteView.display", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0));
        _inFlight = dispatch_semaphore_create(3);
        _refreshHz=60;
        _cameraMotion=YES;
        _protectForeground=YES;
        _protectSight=YES;
        _isGenerated = [NSMutableArray array];
        _mode = LVUpscaleModeUltraM4;
        _smaaEnabled = YES;
        _lastMode = _mode;
        _warmupMs = -1.0;
        _snapWarmupMs = -1.0;
        _times = [NSMutableArray array];
        _presentTimes = [NSMutableArray array];

        _device = MTLCreateSystemDefaultDevice();
        _surface = [CAMetalLayer layer];
        _surface.device = _device;
        _surface.pixelFormat = MTLPixelFormatBGR10A2Unorm;
        _surface.framebufferOnly = NO;
        _surface.maximumDrawableCount = 3;
        _surface.backgroundColor = NSColor.blackColor.CGColor;
        _colorSRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        _surface.colorspace = _colorSRGB;
        self.wantsLayer = YES;
        self.layer = _surface;

        if (_device) {
            _commands = [_device newCommandQueue];
            NSDictionary *cacheTexAttrs = @{
                (id)kCVMetalTextureUsage: @(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget)
            };
            CVMetalTextureCacheCreate(NULL, NULL, _device, (__bridge CFDictionaryRef)cacheTexAttrs, &_texCache);

            NSError *err = nil;
            id<MTLLibrary> lib = [_device newLibraryWithSource:kLVMetalSource options:nil error:&err];
            if (err || !lib) NSLog(@"Metal compile error: %@", err);
            if (lib) {
                _psoNV12ToRGBA = [self makePSO:lib name:@"nv12_to_rgba"];
                _psoRGBAToRGBA = [self makePSO:lib name:@"rgba_to_rgba"];
                _psoFGLumaDown2RGBA = [self makePSO:lib name:@"fg_luma_down2_rgba"];
                _psoFGLumaDown2 = [self makePSO:lib name:@"fg_luma_down2"];
                _psoFGFlowCoarse = [self makePSO:lib name:@"fg_flow_coarse"];
                _psoFGFlowRefine = [self makePSO:lib name:@"fg_flow_refine"];
                _psoFGFlowRefineHalf = [self makePSO:lib name:@"fg_flow_refine_half"];
                _psoFGFlowMedian = [self makePSO:lib name:@"fg_flow_median"];
                _psoFGFlowBilateral = [self makePSO:lib name:@"fg_flow_bilateral"];
                _psoFGVeyraRefine = [self makePSO:lib name:@"fg_veyra_flow_refine"];
                _psoFGVeyraFill = [self makePSO:lib name:@"fg_veyra_flow_fill"];
                _psoFGUiMask = [self makePSO:lib name:@"fg_ui_mask"];
                _psoCamera = [self makePSO:lib name:@"fg_camera"];
                _psoMotionAA = [self makePSO:lib name:@"fg_motion_aa"];
                _psoLayerRefine = [self makePSO:lib name:@"fg_layer_refine"];
                _psoShortMotion = [self makePSO:lib name:@"fg_short_motion"];
                _psoRigid = [self makePSO:lib name:@"fg_rigid"];
                _psoSurface = [self makePSO:lib name:@"fg_surface"];
                _psoEdgeRecovery = [self makePSO:lib name:@"fg_recover_edges"];
                _psoFGWarp = [self makePSO:lib name:@"fg_warp_rgba16f"];
                _psoPrecleanY = [self makePSO:lib name:@"preclean_nv12_y"];
                _psoPrecleanUV = [self makePSO:lib name:@"preclean_nv12_uv"];
                _psoSMAAEdges = [self makePSO:lib name:@"smaa_edges"];
                _psoSMAAWeights = [self makePSO:lib name:@"smaa_weights"];
                _psoSMAABlend = [self makePSO:lib name:@"smaa_blend"];
                _psoMotion4x = [self makePSO:lib name:@"estimate_motion_4x"];
                _psoUltraTAARGBA = [self makePSO:lib name:@"ultra_taa_rgba_1080p"];
                _psoUltraRCAS = [self makePSO:lib name:@"ultra_rcas_grade_1080p"];
                _psoPresent = [self makePSO:lib name:@"present_1080p"];
            }
            [self ensureUltraTexturesWidth:kOutW height:kOutH];
        }
        self.details = (_device && _psoPresent) ? LVL(@"Waiting for frame", @"Ожидание кадра") : LVL(@"Metal GPU unavailable", @"Metal GPU недоступен");
    }
    return self;
}

- (void)layout { [super layout]; [self resizeSurface]; }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self resizeSurface]; }
- (void)resizeSurface {
    CGSize size = [self convertRectToBacking:self.bounds].size;
    if (size.width > 0 && size.height > 0) _surface.drawableSize = size;
}

- (void)setMode:(NSInteger)mode {
    @synchronized(self) {
        if (_mode == mode) return;
        _mode = mode;
        [self resetStatsLocked];
    }
}

- (NSInteger)mode {
    @synchronized(self) { return _mode; }
}

- (void)setOledColors:(BOOL)oledColors {
    @synchronized(self) {
        if (_oledColors == oledColors) return;
        _oledColors = oledColors;
        [self resetStatsLocked];
    }
}

- (BOOL)oledColors {
    @synchronized(self) { return _oledColors; }
}

- (void)setSmaaEnabled:(BOOL)smaaEnabled {
    @synchronized(self) {
        if (_smaaEnabled == smaaEnabled) return;
        _smaaEnabled = smaaEnabled;
        [self resetStatsLocked];
    }
}

- (BOOL)smaaEnabled {
    @synchronized(self) { return _smaaEnabled; }
}

- (void)setFrameGenEnabled:(BOOL)frameGenEnabled {
    @synchronized(self) {
        if (_frameGenEnabled == frameGenEnabled) return;
        _frameGenEnabled = frameGenEnabled;
        [self resetStatsLocked];
    }
    dispatch_async(_work, ^{
        [self resetFrameGenState]; self->_historyValid=NO; self.gpuSeconds=0;
    });
}

- (BOOL)frameGenEnabled {
    @synchronized(self) { return _frameGenEnabled; }
}

- (BOOL)ensureUltraTexturesWidth:(int)w height:(int)h {
    int mw = MAX(1, (w + 3) / 4);
    int mh = MAX(1, (h + 3) / 4);
    if (_ultraOutW == w && _ultraOutH == h && _frame1080 && _ultra1080 &&
        _historyTex[0] && _historyTex[1] && _motionTex &&
        (int)_motionTex.width == mw && (int)_motionTex.height == mh) {
        return YES;
    }
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    _ultra1080 = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _frame1080 = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _historyTex[0] = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _historyTex[1] = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _motionTex = [self makeTex:mw height:mh format:MTLPixelFormatRGBA16Float usage:rw];
    _ultraOutW = w;
    _ultraOutH = h;
    _historyValid = NO;
    return _ultra1080 && _frame1080 && _historyTex[0] && _historyTex[1] && _motionTex;
}

- (void)setGeneration:(NSUInteger)generation {
    @synchronized(self) {
        if (_generation == generation) return;
        _generation = generation;
        [self resetStatsLocked];
    }
}

- (NSUInteger)generation {
    @synchronized(self) { return _generation; }
}

- (void)resetStatsLocked {
    _skipped = _replaced = _notPresented = _noSurface = _gaps = _shortGaps = _startupDrops = 0;
    _delay = (LVPresentationDelay){0};
    _yielded = 0;
    memset(_stepBins,0,sizeof(_stepBins));
    memset(_latencyBins,0,sizeof(_latencyBins));
    _generated = _real = _late = _cuts = 0; _lastShown=0; _firstShown=0;
    [_isGenerated removeAllObjects];
    _warmupMs = -1.0;
    [_times removeAllObjects];
    [_presentTimes removeAllObjects];
    _snapMode = _mode;
    _snapWarmupMs = -1.0;
    _snapFps = 0.0;
    _snapP50 = 0.0;
    _snapP95 = 0.0;
    _snapSkipped = 0;
    _snapCount = 0;
    self.currentFps = 0.0;
    self.resolutionSummary = nil;
}

- (void)dealloc {

    if (_texCache) { CFRelease(_texCache); _texCache = NULL; }
    if (_colorSRGB) { CGColorSpaceRelease(_colorSRGB); _colorSRGB = NULL; }
}

- (void)discardIncompleteFrame:(LVImage *)frame buffer:(id<MTLCommandBuffer>)cb {
    [cb commit]; // release any retained source planes via completion handlers
    @synchronized(self) { if (frame.generation == _generation) _skipped++; }
    [self resetFrameGenState];
    _historyValid=NO;
}

- (void)resetFrameGenState {
    _fgHasPrev = NO;
    _lazySource = nil;
    _priorCamera=nil; _priorDuration=0;
    _clock = (LVCadence){0};
    self.gpuSeconds=0;
    _maskValid = NO;
    _fgPrevPts = 0;
}

- (BOOL)ensureFrameGenSessionWidth:(int)w height:(int)h sourceWidth:(int)sw sourceHeight:(int)sh {
    if (_fgTex[0] && _fgTex[1] && _fgMidTex && _fgWidth == w && _fgHeight == h && _srcWidth == sw && _srcHeight == sh &&
        _fgLuma[0][0] && _fgLuma[0][4] && _fgFlowFwd[0] && _fgFlowBwd[0] && _fgFlowTmp[0] &&
        _fgUiMask[0] && _fgUiMask[1] && _fgRefinedTex && _fgShort && _fgRigid && _fgSurface && _fgLayer) {
        return YES;
    }
    [self resetFrameGenState];
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    _fgTex[0] = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _fgTex[1] = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _fgEdgeScratch=nil;
    _fgMidTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    if (!_fgTex[0] || !_fgTex[1] || !_fgMidTex) return NO;

    _srcWidth=sw; _srcHeight=sh;
    int lw[5],lh[5];
    for(int k=0;k<5;k++){
        int scale=2<<k;
        lw[k]=(sw+scale-1)/scale;
        lh[k]=(sh+scale-1)/scale;
    }
    for (int lvl = 0; lvl < 5; lvl++) {
        _fgLuma[0][lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatR16Float usage:rw];
        _fgLuma[1][lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatR16Float usage:rw];
        _fgFlowFwd[lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatRG16Float usage:rw];
        _fgFlowBwd[lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatRG16Float usage:rw];
        _fgFlowTmp[lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatRG16Float usage:rw];
        if (!_fgLuma[0][lvl] || !_fgLuma[1][lvl] || !_fgFlowFwd[lvl] || !_fgFlowBwd[lvl] || !_fgFlowTmp[lvl]) return NO;
    }
    _fgUiMask[0] = [self makeTex:lw[0] height:lh[0] format:MTLPixelFormatRG16Float usage:rw];
    _fgUiMask[1] = [self makeTex:lw[0] height:lh[0] format:MTLPixelFormatRG16Float usage:rw];
    _fgRefinedTex = [self makeTex:lw[0] height:lh[0] format:MTLPixelFormatRGBA16Float usage:rw];
    _fgShort = [self makeTex:(w+5)/6 height:(h+5)/6 format:MTLPixelFormatRGBA16Float usage:rw];
    _fgLayer = [self makeTex:(w+2)/3 height:(h+2)/3 format:MTLPixelFormatRGBA16Float usage:rw];
    _fgRigid = [self makeTex:(w+9)/10 height:(h+9)/10 format:MTLPixelFormatRGBA16Float usage:rw];
    _fgSurface = [self makeTex:(w+4)/5 height:(h+4)/5 format:MTLPixelFormatRGBA32Float usage:rw];
    if (!_fgRigid || !_fgSurface || !_fgLayer || !_fgShort || !_fgUiMask[0] || !_fgUiMask[1] || !_fgRefinedTex) return NO;

    _fgIdx = 0;
    _fgMaskIdx = 0;
    _fgHasPrev = NO;
    _lazySource = nil;
    _fgWidth = w;
    _fgHeight = h;
    return YES;
}

- (BOOL)presentTexture:(id<MTLTexture>)tex
          commandBuffer:(id<MTLCommandBuffer>)cb
                 frame:(LVImage *)frame
                inW:(int)inW inH:(int)inH
               outW:(int)outW outH:(int)outH
              actual:(NSString *)actual
                mode:(NSInteger)mode {
    // Finish the offscreen processing on the same ordered Metal queue while
    // waiting for Core Animation. Never present an empty second command buffer.
    if(frame.synthetic || !frame.hasMidpoint){
        id<MTLCommandBuffer> display=[_commands commandBuffer];
        if(display){
            [cb commit];
            cb=display;
        }
    }
    dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
    dispatch_semaphore_t inFlight = _inFlight;
    id<CAMetalDrawable> draw = [_surface nextDrawable];
    if (!draw) {
        @synchronized(self){if(frame.synthetic) _late++; else { _skipped++;_noSurface++; }}
        [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
            (void)frame;
            dispatch_semaphore_signal(inFlight);
        }];
        [cb commit];
        return YES;
    }

    int dw = (int)draw.texture.width;
    int dh = (int)draw.texture.height;
    double fit = MIN((double)dw / outW, (double)dh / outH);
    int vw = MAX(1, (int)llround(outW * fit));
    int vh = MAX(1, (int)llround(outH * fit));
    int vx = MAX(0, (dw - vw) / 2);
    int vy = MAX(0, (dh - vh) / 2);

    LVPresentParams pp = {
        .rect = {(uint32_t)vx, (uint32_t)vy, (uint32_t)vw, (uint32_t)vh},
        .ditherAmp = (draw.texture.pixelFormat == MTLPixelFormatBGR10A2Unorm) ? (1.0f / 1023.0f) : (1.0f / 255.0f),
        .framePhase = _framePhase,
    };
    id<MTLComputeCommandEncoder> presEnc = [cb computeCommandEncoder];
    if (!presEnc) {
        @synchronized(self) { if (frame.synthetic) _late++; else _skipped++; }
        [cb addCompletedHandler:^(id<MTLCommandBuffer> result) {
            (void)frame;
            dispatch_semaphore_signal(inFlight);
        }];
        [cb commit];
        return YES;
    }
    [presEnc setTexture:tex atIndex:0];
    [presEnc setTexture:draw.texture atIndex:1];
    [presEnc setBytes:&pp length:sizeof(pp) atIndex:0];
    dispatch2D(presEnc, _psoPresent, dw, dh);
    [presEnc endEncoding];

    [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
        (void)frame;
        dispatch_semaphore_signal(inFlight);
    }];

    if (frame.generation != self.generation || (frame.synthetic && !self.frameGenEnabled)) {
        [cb commit];
        return YES;
    }

    [draw addPresentedHandler:^(id<MTLDrawable> shown) {
        @synchronized(self) {
            if (self->_generation != frame.generation || self->_mode != mode) return;
            if (shown.presentedTime<=0) {
                if (frame.synthetic) self->_late++;
                else {
                    self->_skipped++;
                    self->_notPresented++;
                    if (!self->_firstShown) self->_startupDrops++;
                }
                return;
            }
            double ms = 1000.0 * (shown.presentedTime - frame.arrival);
            if (ms < 0) return;
            if (!frame.synthetic)
                lvObserveDelay(&self->_delay, frame.seq, ms*.001, frame.delayBudget);
            if(self->_firstShown==0)self->_firstShown=shown.presentedTime;
            double interval=shown.presentedTime-self->_lastShown;
            if(self->_lastShown>0 && interval>0) {
                self->_stepBins[MIN(200L,lrint(interval*2000.))]++;
                double vsync=1./MAX(30.,self.refreshHz);
                if(interval>1.5*vsync) self->_gaps++;
                if(interval<.5*vsync) self->_shortGaps++;
            }
            self->_lastShown=shown.presentedTime;
            BOOL cut=frame.synthetic && frame.scene && ((const float *)frame.scene.contents)[3]>.5f;
            if(cut) self->_cuts++;
            else if(frame.synthetic) self->_generated++;
            else self->_real++;
            [self->_isGenerated addObject:@(cut ? 2 : (frame.synthetic ? 1 : 0))];
            [self->_presentTimes addObject:@(shown.presentedTime)];
            while (self->_presentTimes.count > 2 &&
                   (self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue) > 2.0) {
                [self->_presentTimes removeObjectAtIndex:0];
                [self->_isGenerated removeObjectAtIndex:0];
            }
            double fps = 0.0;
            if (self->_presentTimes.count >= 2) {
                double span = self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue;
                if (span > 0.005) fps = (double)(self->_presentTimes.count - 1) / span;
            }
            if (!frame.synthetic) self->_latencyBins[MIN(1000LL,llround(ms*2.0))]++;
            if (frame.synthetic) { /* Latencies are for originals only. */ } else if (self->_warmupMs < 0.0) {
                self->_warmupMs = ms;
            } else {
                [self->_times addObject:@(ms)];
                if (self->_times.count > 180) [self->_times removeObjectAtIndex:0];
            }

            self->_snapMode = mode;
            self->_snapAlgo = actual;
            self->_snapInW = inW; self->_snapInH = inH;
            self->_snapOutW = outW; self->_snapOutH = outH;
            self->_snapDrawW = dw; self->_snapDrawH = dh;
            self->_snapWarmupMs = self->_warmupMs;
            self->_snapFps = fps;
            self.currentFps = fps;
            self->_snapSkipped = self->_skipped;
            self->_snapCount = self->_times.count;

            if (shown.presentedTime - self->_lastStatsCalc >= 0.20 || self->_lastStatsCalc <= 0.0) {
                self->_lastStatsCalc = shown.presentedTime;
                double p50 = 0.0, p95 = 0.0;
                if (self->_times.count > 0) {
                    NSArray *s = [self->_times sortedArrayUsingSelector:@selector(compare:)];
                    p50 = [s[s.count / 2] doubleValue];
                    p95 = [s[(s.count - 1) * 95 / 100] doubleValue];
                }
                self->_snapP50 = p50;
                self->_snapP95 = p95;
                self.resolutionSummary = (inW == outW && inH == outH)
                    ? [NSString stringWithFormat:@"%d×%d", inW, inH]
                    : [NSString stringWithFormat:@"%d×%d→%d×%d", inW, inH, outW, outH];
                NSString *latPart = self->_times.count > 0
                    ? [NSString stringWithFormat:LVL(@"Mac p50 %.1f / p95 %.1f ms", @"Mac p50 %.1f / p95 %.1f мс"), p50, p95]
                    : LVL(@"Mac measuring…", @"Mac замер…");
                NSString *disp = self.displayInfo;
                NSString *dispSuffix = disp.length ? [NSString stringWithFormat:@" · %@", disp] : @"";
                self.details = [NSString stringWithFormat:LVL(@"In %d×%d → Out %d×%d · %@ · %.1f fps · drop %lu · warmup %.1f ms · %@%@", @"Вход %d×%d → выход %d×%d · %@ · %.1f к/с · пропуск %lu · прогрев %.1f мс · %@%@"),
                                inW, inH, outW, outH, actual, fps, (unsigned long)self->_skipped, self->_warmupMs, latPart, dispSuffix];
            }
        }
    }];

    if(frame.spacing>0) [cb presentDrawable:draw afterMinimumDuration:frame.spacing];
    else [cb presentDrawable:draw];
    [cb commit];
    return YES;
}


// Defer the pyramid until a pair actually needs interpolation. Retain at
// most one source and the frame used by any in-flight GPU commands.
- (BOOL)encodeLumaSource:(id)source index:(int)idx buffer:(id<MTLCommandBuffer>)cb
                 encoder:(id<MTLComputeCommandEncoder>)enc {
    CVPixelBufferRef raw=(__bridge CVPixelBufferRef)source;
    id<MTLTexture> y=nil;
    CVMetalTextureRef ref=NULL;
    OSType fmt=CVPixelBufferGetPixelFormatType(raw);
    BOOL nv12=isNV12Format(fmt);
    MTLPixelFormat format=nv12?MTLPixelFormatR8Unorm:
        (fmt==kCVPixelFormatType_64RGBAHalf?MTLPixelFormatRGBA16Float:MTLPixelFormatBGRA8Unorm);
    if(!nv12 && fmt!=kCVPixelFormatType_64RGBAHalf && fmt!=kCVPixelFormatType_32BGRA)return NO;
    CVReturn rc=CVMetalTextureCacheCreateTextureFromImage(NULL,_texCache,raw,NULL,format,
        CVPixelBufferGetWidth(raw),CVPixelBufferGetHeight(raw),0,&ref);
    if(rc==kCVReturnSuccess && ref)y=CVMetalTextureGetTexture(ref);
    if(!y){if(ref)CFRelease(ref);return NO;}
    [cb addCompletedHandler:^(id<MTLCommandBuffer> result){(void)source;CFRelease(ref);}];
    [enc setTexture:y atIndex:0];
    [enc setTexture:_fgLuma[idx][0] atIndex:1];
    dispatch2D(enc,nv12?_psoFGLumaDown2:_psoFGLumaDown2RGBA,_fgLuma[idx][0].width,_fgLuma[idx][0].height);
    for(int level=1;level<5;level++){
        [enc setTexture:_fgLuma[idx][level-1] atIndex:0];
        [enc setTexture:_fgLuma[idx][level] atIndex:1];
        dispatch2D(enc,_psoFGLumaDown2,_fgLuma[idx][level].width,_fgLuma[idx][level].height);
    }
    return YES;
}

- (void)processFrameGen:(LVImage *)frame {
    if(frame.generation!=self.generation)return;
    if (!self.frameGenEnabled ||
        !_psoCamera || !_psoMotionAA || !_psoRigid || !_psoSurface || !_psoFGWarp || !_psoLayerRefine || !_psoShortMotion || !_psoFGLumaDown2RGBA || !_psoFGLumaDown2 ||
        !_psoFGFlowCoarse || !_psoFGFlowRefine || !_psoFGFlowRefineHalf || !_psoFGUiMask) {
        [self resetFrameGenState];
        [self drawFrame:frame drawable:nil];
        return;
    }

    NSInteger mode = self.mode;
    BOOL oled = self.oledColors;
    BOOL smaa = self.smaaEnabled;
    if (frame.generation != _lastGeneration || mode != _lastMode) {
        _historyValid = NO;
        _historySeq = 0;
        _lastMode = mode;
        _lastGeneration = frame.generation;
        _qhdPressure=0; _capFG1080=NO;
        [self resetFrameGenState];
    }

    CVPixelBufferRef raw = (__bridge CVPixelBufferRef)frame.pixels;
    int w = (int)CVPixelBufferGetWidth(raw);
    int h = (int)CVPixelBufferGetHeight(raw);
    int targetW = w, targetH = h;
    if (mode != LVUpscaleModeNative) {
        CGSize drawSize = _surface.drawableSize;
        int estDW = MAX(1, (int)llround(drawSize.width));
        int estDH = MAX(1, (int)llround(drawSize.height));
        double estFit = MIN((double)estDW / w, (double)estDH / h);
        int estVW = MAX(1, (int)llround(w * estFit));
        int estVH = MAX(1, (int)llround(h * estFit));
        targetW = MAX(kOutW, w);
        targetH = MAX(kOutH, h);
        if(_srcWidth!=w || _srcHeight!=h || estVW<2300 || estVH<1290) {
            _qhdPressure=0; _capFG1080=NO;
        } else if(_fgWidth==kQhdW && !_capFG1080 && _clock.period>0){
            if(self.gpuSeconds>_clock.period*.78 || CACurrentMediaTime()-frame.arrival>_clock.period)
                _qhdPressure+=2;
            else if(_qhdPressure) _qhdPressure--;
            if(_qhdPressure>=6)_capFG1080=YES;
        }
        if (!_capFG1080 && !(self.videoSR && w==1280 && h==720) && w <= kOutW && h <= kOutH && estVW >= 2300 && estVH >= 1290) {
            targetW = kQhdW;
            targetH = kQhdH;
        }
    }

    if (![self ensureFrameGenSessionWidth:targetW height:targetH sourceWidth:w sourceHeight:h]) {
        [self resetFrameGenState];
        [self drawFrame:frame drawable:nil];
        return;
    }

    int currIdx = _fgIdx;
    int prevIdx = currIdx ^ 1;
    id<MTLTexture> currTex = _fgTex[currIdx];
    id<MTLTexture> prevTex = _fgTex[prevIdx];

    OSType fmt=CVPixelBufferGetPixelFormatType(raw);
    BOOL adjacent=_fgHasPrev && frame.seq==_prevSeq+1 && frame.generation==_fgPrevGen &&
        frame.pts>_fgPrevPts && frame.arrival-_lastArrival<.12 &&
        fmt==_srcFormat && _prevSR==self.videoSR && _prevAA==smaa && _prevOLED==oled;
    double dt=adjacent?(frame.pts-_fgPrevPts)*1e-6:0;
    double hz=self.refreshHz, gpu=self.gpuSeconds;
    BOOL lowLatency=self.lowLatency;
    LVPlan plan=lvPlan(&_clock,dt,hz,gpu,adjacent,lowLatency);
    if(plan.reset) { _historyValid=NO; _maskValid=NO; }
    _prevSR=self.videoSR; _srcFormat=fmt; _prevSeq=frame.seq; _prevAA=smaa; _prevOLED=oled; _lastArrival=frame.arrival;
    double now=CACurrentMediaTime();
    double age=now-frame.arrival;
    @synchronized(self) {
        if (_generation != frame.generation || _mode != mode) return;
        BOOL backlog=_pending && _pending.generation==frame.generation;
        if(plan.extra && (age>(lowLatency?.38:.88)*dt ||
           (backlog && age>.50*dt) || (lowLatency && age+gpu>plan.step))) {
            _late+=plan.extra;
            plan.extra=0;
        }
        frame.delayBudget=lvDelayBudget(plan,_clock.period,gpu,lowLatency);
        if (lvYieldMidpoint(&_delay, frame.seq, plan, frame.delayBudget, lowLatency)) {
            _late++;
            _yielded++;
            plan.extra=0;
        }
    }
    BOOL canInterp=plan.extra>0;
    id<MTLBuffer> scene=canInterp?[_device newBufferWithLength:96 options:MTLResourceStorageModeShared]:nil;
    if (!scene) {canInterp=NO; plan.extra=0;}
    _framePhase = fmodf(_framePhase + 1.0f, 64.0f);
    id<MTLCommandBuffer> cb = [_commands commandBuffer];
    if(!cb){[self resetFrameGenState];[self drawFrame:frame drawable:nil];return;}
    [cb addCompletedHandler:^(id<MTLCommandBuffer> result){
        double elapsed=result.GPUEndTime-result.GPUStartTime;
        if(elapsed>0 && result.status==MTLCommandBufferStatusCompleted){
            if(frame.generation!=self.generation)return;
            double old=self.gpuSeconds;
            elapsed=fmin(.050,elapsed);
            self.gpuSeconds=old>0?old*.80+elapsed*.20:elapsed;
        }
    }];
    id<MTLComputeCommandEncoder> pyrEnc=nil;
    if(canInterp){
        pyrEnc=[cb computeCommandEncoder];
        if(!pyrEnc || (_lazySource && ![self encodeLumaSource:_lazySource index:prevIdx buffer:cb encoder:pyrEnc]) ||
           ![self encodeLumaSource:frame.pixels index:currIdx buffer:cb encoder:pyrEnc]){
            canInterp=NO; plan.extra=0;
        }
    }
    _lazySource=canInterp?nil:frame.pixels;
    if(!canInterp)_priorCamera=nil;
    if(!canInterp)_maskValid=NO;
    id<MTLTexture> fwdOut[5]={nil}, bwdOut[5]={nil};
    if (canInterp) {
        // Coarse-to-fine 1/32 -> 1/16 -> 1/8 -> 1/4 bidirectional flow + median9 + Veyra FlowRefine/FlowFill.
        BOOL useVeyra = (_psoFGVeyraRefine != nil && _psoFGVeyraFill != nil && _fgRefinedTex != nil);

        int minLvl = useVeyra ? 1 : 0;
        for (int dir = 0; dir < 2; dir++) {
            id<MTLTexture> __strong *srcL = (dir == 0) ? _fgLuma[prevIdx] : _fgLuma[currIdx];
            id<MTLTexture> __strong *dstL = (dir == 0) ? _fgLuma[currIdx] : _fgLuma[prevIdx];
            id<MTLTexture> __strong *outF = (dir == 0) ? _fgFlowFwd : _fgFlowBwd;

            [pyrEnc setTexture:srcL[4] atIndex:0];
            [pyrEnc setTexture:dstL[4] atIndex:1];
            [pyrEnc setTexture:_fgFlowTmp[4] atIndex:2];
            dispatch2D(pyrEnc, _psoFGFlowCoarse, outF[4].width, outF[4].height);
            if (_psoFGFlowMedian) {
                [pyrEnc setTexture:_fgFlowTmp[4] atIndex:0];
                [pyrEnc setTexture:outF[4] atIndex:1];
                dispatch2D(pyrEnc, _psoFGFlowMedian, outF[4].width, outF[4].height);
            }

            for (int lvl = 3; lvl >= minLvl; lvl--) {
                id<MTLComputePipelineState> pso = (lvl == 0) ? _psoFGFlowRefineHalf : _psoFGFlowRefine;
                [pyrEnc setTexture:srcL[lvl] atIndex:0];
                [pyrEnc setTexture:dstL[lvl] atIndex:1];
                [pyrEnc setTexture:_psoFGFlowMedian ? outF[lvl + 1] : _fgFlowTmp[lvl + 1] atIndex:2];
                [pyrEnc setTexture:_fgFlowTmp[lvl] atIndex:3];
                dispatch2D(pyrEnc, pso, outF[lvl].width, outF[lvl].height);
                if (_psoFGFlowMedian) {
                    [pyrEnc setTexture:_fgFlowTmp[lvl] atIndex:0];
                    [pyrEnc setTexture:outF[lvl] atIndex:1];
                    dispatch2D(pyrEnc, _psoFGFlowMedian, outF[lvl].width, outF[lvl].height);
                    if (lvl <= 1 && _psoFGFlowBilateral) {
                        [pyrEnc setTexture:outF[lvl] atIndex:0];
                        [pyrEnc setTexture:dstL[lvl] atIndex:1];
                        [pyrEnc setTexture:_fgFlowTmp[lvl] atIndex:2];
                        dispatch2D(pyrEnc, _psoFGFlowBilateral, outF[lvl].width, outF[lvl].height);
                        [pyrEnc setTexture:_fgFlowTmp[lvl] atIndex:0];
                        [pyrEnc setTexture:dstL[lvl] atIndex:1];
                        [pyrEnc setTexture:outF[lvl] atIndex:2];
                        dispatch2D(pyrEnc, _psoFGFlowBilateral, outF[lvl].width, outF[lvl].height);
                    }
                } else if (_psoFGFlowBilateral) {
                    [pyrEnc setTexture:_fgFlowTmp[lvl] atIndex:0];
                    [pyrEnc setTexture:dstL[lvl] atIndex:1];
                    [pyrEnc setTexture:outF[lvl] atIndex:2];
                    dispatch2D(pyrEnc, _psoFGFlowBilateral, outF[lvl].width, outF[lvl].height);
                }
            }
            for (int lvl = minLvl; lvl < 5; lvl++) {
                if (dir == 0) fwdOut[lvl] = (_psoFGFlowMedian || _psoFGFlowBilateral) ? outF[lvl] : _fgFlowTmp[lvl];
                else bwdOut[lvl] = (_psoFGFlowMedian || _psoFGFlowBilateral) ? outF[lvl] : _fgFlowTmp[lvl];
            }
        }
        if (useVeyra) {
            NSUInteger fw = _fgFlowFwd[0].width, fh = _fgFlowFwd[0].height;
            [pyrEnc setTexture:fwdOut[1] atIndex:0];
            [pyrEnc setTexture:_fgLuma[prevIdx][0] atIndex:1];
            [pyrEnc setTexture:_fgLuma[currIdx][0] atIndex:2];
            [pyrEnc setTexture:bwdOut[1] atIndex:3];
            [pyrEnc setTexture:_fgRefinedTex atIndex:4];
            dispatch2D(pyrEnc, _psoFGVeyraRefine, fw, fh);
            [pyrEnc setTexture:_fgRefinedTex atIndex:0];
            [pyrEnc setTexture:_fgLuma[currIdx][0] atIndex:1];
            [pyrEnc setTexture:_fgFlowFwd[0] atIndex:2];
            dispatch2D(pyrEnc, _psoFGVeyraFill, fw, fh);
            fwdOut[0] = _fgFlowFwd[0];

            [pyrEnc setTexture:bwdOut[1] atIndex:0];
            [pyrEnc setTexture:_fgLuma[currIdx][0] atIndex:1];
            [pyrEnc setTexture:_fgLuma[prevIdx][0] atIndex:2];
            [pyrEnc setTexture:fwdOut[1] atIndex:3];
            [pyrEnc setTexture:_fgRefinedTex atIndex:4];
            dispatch2D(pyrEnc, _psoFGVeyraRefine, fw, fh);
            [pyrEnc setTexture:_fgRefinedTex atIndex:0];
            [pyrEnc setTexture:_fgLuma[prevIdx][0] atIndex:1];
            [pyrEnc setTexture:_fgFlowBwd[0] atIndex:2];
            dispatch2D(pyrEnc, _psoFGVeyraFill, fw, fh);
            bwdOut[0] = _fgFlowBwd[0];
        }

        [pyrEnc setTexture:_fgLuma[prevIdx][0] atIndex:0];
        [pyrEnc setTexture:_fgLuma[currIdx][0] atIndex:1];
        [pyrEnc setTexture:fwdOut[0] atIndex:2];
        [pyrEnc setBuffer:scene offset:0 atIndex:0];
        if(_priorCamera && !plan.reset && fabs(dt-_priorDuration)<.12*dt)
            [pyrEnc setBuffer:_priorCamera offset:0 atIndex:1];
        else
            [pyrEnc setBytes:(float[24]){0} length:96 atIndex:1];
        [pyrEnc setTexture:_fgLuma[prevIdx][2] atIndex:3];
        [pyrEnc setTexture:_fgLuma[currIdx][2] atIndex:4];
        [pyrEnc setComputePipelineState:_psoCamera];
        [pyrEnc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(256,1,1)];
        _priorCamera=scene;
        _priorDuration=dt;
        uint32_t valid=_maskValid;
        [pyrEnc setBytes:&valid length:sizeof(valid) atIndex:1];
        int nextMask = _fgMaskIdx ^ 1;
        [pyrEnc setTexture:_fgLuma[prevIdx][0] atIndex:0];
        [pyrEnc setTexture:_fgLuma[currIdx][0] atIndex:1];
        [pyrEnc setTexture:fwdOut[0] atIndex:2];
        [pyrEnc setTexture:_fgUiMask[_fgMaskIdx] atIndex:3];
        [pyrEnc setTexture:_fgUiMask[nextMask] atIndex:4];
        dispatch2D(pyrEnc, _psoFGUiMask, _fgUiMask[0].width, _fgUiMask[0].height);
        _fgMaskIdx = nextMask;

        _maskValid=YES;
    }
    [pyrEnc endEncoding];
    NSString *actual = LVL(@"Linear", @"Линейный");
    if (mode == LVUpscaleModeNative) {
        // A failed conversion must never turn last pair's midpoint into a real frame.
        if (![self encodeConvert:raw toTex:currTex filterMode:0 oledColors:oled cleanChroma:NO commandBuffer:cb]) {
            [self discardIncompleteFrame:frame buffer:cb];
            return;
        }
        actual = [NSString stringWithFormat:LVL(@"Original (%d×%d)", @"Оригинал (%d×%d)"), w, h];
    } else {
        if (![self ensureUltraTexturesWidth:targetW height:targetH]) {
            [cb commit]; [self resetFrameGenState];
            [self drawFrame:frame drawable:nil];
            return;
        }
        id<MTLTexture> ultraIn = nil;
        BOOL usedSpatial = NO;
        if (w < targetW || h < targetH) {
            ultraIn = [self encodeMetalFXFromBuffer:raw outWidth:targetW outHeight:targetH
                                               smaa:smaa cleanChroma:YES commandBuffer:cb];
            usedSpatial = (ultraIn != nil);
        }
        if (!ultraIn) {
            if (smaa && _psoSMAAEdges && _psoSMAAWeights && _psoSMAABlend) {
                if (!_smaaSrcTex || (int)_smaaSrcTex.width != w || (int)_smaaSrcTex.height != h) {
                    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    _smaaSrcTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
                }
                if (_smaaSrcTex &&
                    [self encodeConvert:raw toTex:_smaaSrcTex filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb] &&
                    w == targetW && h == targetH &&
                    [self encodeSMAAFrom:_smaaSrcTex to:_ultra1080 commandBuffer:cb]) {
                    ultraIn = _ultra1080;
                }
            }
            if (!ultraIn) {
                if (![self encodeConvert:raw toTex:_ultra1080 filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb]) {
                    [self discardIncompleteFrame:frame buffer:cb];
                    return;
                }
                ultraIn = _ultra1080;
            }
        }
        BOOL needTAA = (w < targetW || h < targetH || smaa);
        uint32_t useTSR=self.temporalSR && usedSpatial && !_usedSR && smaa &&
            _psoSMAAEdges && _psoSMAAWeights && _psoSMAABlend && _psoMotion4x &&
            _spatialIn.width==w && _spatialIn.height==h;
        OSType histFormat=CVPixelBufferGetPixelFormatType((__bridge CVPixelBufferRef)frame.pixels);
        if (_priorTSR!=useTSR || _historyAA!=smaa || _historyW!=w || _historyH!=h || _historyFormat!=histFormat)
            _historyValid=NO;
        _priorTSR=useTSR; _historyAA=smaa; _historyW=w; _historyH=h; _historyFormat=histFormat;
        if(_priorSR!=(usedSpatial && _usedSR)) _historyValid=NO;
        _priorSR=usedSpatial && _usedSR;
        BOOL continuous = needTAA && _historyValid && (frame.seq == _historySeq + 1);
        LVColorParams cp = colorParamsForBuffer(raw, h, oled, continuous, _framePhase, smaa);
        id<MTLTexture> rcasIn = ultraIn;
        if (needTAA) {
            id<MTLTexture> prevHist = _historyTex[_historyIdx];
            id<MTLTexture> nextHist = _historyTex[_historyIdx ^ 1];
            if (smaa && continuous && canInterp) {
                id<MTLComputeCommandEncoder> typed = [cb computeCommandEncoder];
                if (!typed) { [self discardIncompleteFrame:frame buffer:cb]; return; }
                float size[2]={targetW,targetH};
                [typed setTexture:fwdOut[0] atIndex:0];
                [typed setTexture:_motionTex atIndex:1];
                [typed setTexture:bwdOut[0] atIndex:2];
                [typed setBytes:size length:sizeof(size) atIndex:0];
                dispatch2D(typed,_psoMotionAA,_motionTex.width,_motionTex.height);
                [typed endEncoding];
            } else if (smaa && continuous && _psoMotion4x && _motionTex) {
                id<MTLComputeCommandEncoder> mvEnc = [cb computeCommandEncoder];
                if (!mvEnc) { [self discardIncompleteFrame:frame buffer:cb]; return; }
                [mvEnc setTexture:ultraIn atIndex:0];
                [mvEnc setTexture:prevHist atIndex:1];
                [mvEnc setTexture:_motionTex atIndex:2];
                dispatch2D(mvEnc, _psoMotion4x, _motionTex.width, _motionTex.height);
                [mvEnc endEncoding];
            }
            id<MTLComputeCommandEncoder> taaEnc = [cb computeCommandEncoder];
            if (!taaEnc) { [self discardIncompleteFrame:frame buffer:cb]; return; }
            [taaEnc setTexture:ultraIn atIndex:0];
            [taaEnc setTexture:prevHist atIndex:1];
            [taaEnc setTexture:nextHist atIndex:2];
            [taaEnc setTexture:_motionTex atIndex:3];
            [taaEnc setTexture:(useTSR?_spatialIn:ultraIn) atIndex:4];
            [taaEnc setBytes:&useTSR length:sizeof(useTSR) atIndex:2];
            [taaEnc setBytes:&cp length:sizeof(cp) atIndex:0];
            if (canInterp) [taaEnc setBuffer:scene offset:0 atIndex:1];
            else [taaEnc setBytes:(float[4]){0} length:16 atIndex:1];
            dispatch2D(taaEnc, _psoUltraTAARGBA, targetW, targetH);
            [taaEnc endEncoding];
            rcasIn = nextHist;
            _historyIdx ^= 1;
            _historyValid = YES;
            _historySeq = frame.seq;
        } else {
            _historyValid = NO;
        }
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (!enc) { [self discardIncompleteFrame:frame buffer:cb]; return; }
        [enc setTexture:rcasIn atIndex:0];
        [enc setTexture:currTex atIndex:1];
        [enc setBytes:&cp length:sizeof(cp) atIndex:0];
        dispatch2D(enc, _psoUltraRCAS, targetW, targetH);
        [enc endEncoding];

        NSString *smaaTag = useTSR ? @" + TSR+SMAA" : (smaa ? @" + TAA+SMAA" : @"");
        NSString *bitsTag = (usedSpatial && _spatialFmt != MTLPixelFormatRGBA16Float) ? @"MetalFX" : @"16-bit";
        actual = usedSpatial && _usedSR ? [NSString stringWithFormat:@"Apple Video SR 1080p%@ + RCAS",smaaTag] : usedSpatial
            ? [NSString stringWithFormat:@"Ultra M4 (%@%@ + MetalFX %dp + RCAS)", bitsTag, smaaTag, targetH]
            : (w == targetW && h == targetH
                ? [NSString stringWithFormat:@"Ultra M4 (16-bit%@ + 1080p 1:1 + RCAS)", smaaTag]
                : [NSString stringWithFormat:LVL(@"Ultra M4 (16-bit%@ + linear + RCAS)", @"Ultra M4 (16-bit%@ + линейный + RCAS)"), smaaTag]);
    }
    if (oled) actual = [actual stringByAppendingString:@" + OLED"];
    actual=[actual stringByAppendingString: canInterp?@" + FG 3.0 Hybrid":@" + FG Auto"];
    // Schedule both members of a pair with the same presentation rule.
    // Do not cancel an already encoded warp based on a stale CPU deadline.
    // At native refresh also prevent a USB burst from superseding a real frame.
    double spacing=lvMinimumSpacing(plan.step,hz);
    if (!plan.extra) frame.delayBudget=0;
    for(int n=0;n<plan.extra;n++) {
        float fraction=plan.fraction[n];
        id<MTLComputeCommandEncoder> warpEnc=[cb computeCommandEncoder];
        if (!warpEnc) { [self discardIncompleteFrame:frame buffer:cb]; return; }
        [warpEnc setTexture:prevTex atIndex:0];
        [warpEnc setTexture:currTex atIndex:1];
        BOOL protect=self.protectForeground;
        [warpEnc setBytes:&fraction length:sizeof(fraction) atIndex:0];
        [warpEnc setBuffer:scene offset:0 atIndex:1];
        uint32_t options=(self.cameraMotion?1u:0u)|(self.protectSight?2u:0u)|(protect?4u:0u);
        [warpEnc setBytes:&options length:sizeof(options) atIndex:2];
        if(protect){
            [warpEnc setTexture:_fgShort atIndex:2];
            dispatch2D(warpEnc, _psoShortMotion, _fgShort.width, _fgShort.height);
            [warpEnc setTexture:_fgLayer atIndex:3];
            dispatch2D(warpEnc, _psoLayerRefine, _fgLayer.width, _fgLayer.height);
        }
        [warpEnc setTexture:_fgLayer atIndex:6];
        [warpEnc setTexture:fwdOut[0] atIndex:2];
        [warpEnc setTexture:bwdOut[0] atIndex:3];
        [warpEnc setTexture:_fgUiMask[_fgMaskIdx] atIndex:4];
        [warpEnc setTexture:_fgMidTex atIndex:5];
        [warpEnc setTexture:_fgSurface atIndex:7];
        dispatch2D(warpEnc, _psoSurface, _fgSurface.width, _fgSurface.height);
        [warpEnc setTexture:_fgRigid atIndex:8];
        if(options&1u) dispatch2D(warpEnc, _psoRigid, _fgRigid.width, _fgRigid.height);
        dispatch2D(warpEnc, _psoFGWarp, targetW, targetH);
        [warpEnc endEncoding];

        // A later warp still needs both originals. Only recycle the previous
        // endpoint after its last read. A failed scratch allocation is optional.
        id<MTLTexture> outputMid=_fgMidTex;
        BOOL reuse=n+1==plan.extra;
        if(!reuse && !_fgEdgeScratch && _psoEdgeRecovery)
            _fgEdgeScratch=[self makeTex:targetW height:targetH format:MTLPixelFormatRGBA16Float
                                   usage:MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite];
        id<MTLTexture> restored=reuse?prevTex:_fgEdgeScratch;
        if(restored && _psoEdgeRecovery && prevTex!=currTex){
            id<MTLComputeCommandEncoder> edge=[cb computeCommandEncoder];
            if(edge){
                [edge setTexture:_fgMidTex atIndex:0];
                [edge setTexture:restored atIndex:1];
                [edge setTexture:_fgUiMask[_fgMaskIdx] atIndex:2];
                [edge setBuffer:scene offset:0 atIndex:0];
                dispatch2D(edge,_psoEdgeRecovery,targetW,targetH);
                [edge endEncoding];
                outputMid=restored;
            }
        }
        LVImage *mid=[LVImage new];
        mid.pts=_fgPrevPts+(uint64_t)llround((frame.pts-_fgPrevPts)*fraction);
        mid.seq=frame.seq; mid.arrival=frame.arrival; mid.generation=frame.generation;
        mid.spacing=spacing;
        mid.synthetic=YES; mid.scene=scene;
        [self presentTexture:outputMid commandBuffer:cb frame:mid inW:w inH:h outW:targetW outH:targetH actual:actual mode:mode];
        cb=[_commands commandBuffer];
        if(!cb) { [self resetFrameGenState]; return; }
    }
    frame.hasMidpoint=plan.extra>0;
    frame.spacing=plan.reset ? 0 : spacing;
    [self presentTexture:currTex commandBuffer:cb frame:frame inW:w inH:h outW:targetW outH:targetH actual:actual mode:mode];
    _fgIdx ^= 1;
    _fgHasPrev = YES;

    _fgPrevPts = frame.pts;
    _fgPrevGen = frame.generation;
}

- (void)submit:(CVPixelBufferRef)buffer pts:(uint64_t)pts sequence:(uint64_t)seq arrival:(double)arrival generation:(NSUInteger)gen {
    // Decoding and recording stay active. On return the sequence gap
    // invalidates both temporal filters and the old camera estimate.
    if (self.occluded || !_device || !_psoPresent || gen != self.generation) return;
    LVImage *frame = [LVImage new];
    frame.pixels = (__bridge id)buffer;
    frame.pts = pts; frame.seq = seq; frame.arrival = arrival; frame.generation = gen;
    @synchronized(self) {
        if (gen != _generation) return;
        // Absorb a two-packet burst, but bound the oldest queued frame.
        while(_pending && (_pending.generation!=gen || lvPendingExpired(CACurrentMediaTime(),_pending.arrival,self.lowLatency))){
            if(_pending.generation==gen) { _skipped++;_replaced++; }
            _pending=_nextPending;_nextPending=nil;
        }
        if(_nextPending){
            _skipped++; _replaced++;
            _pending=_nextPending;_nextPending=nil;
        }
        if(_pending)_nextPending=frame;
        else _pending=frame;
        if (_busy) return;
        _busy = YES;
    }
    dispatch_async(_work, ^{
        while (YES) { @autoreleasepool {
            LVImage *next;
            @synchronized(self) {
                // A drawable wait can age both packets with no new submit.
                // Keep the newest even after a stall at end of stream.
                if (self->_nextPending && lvPendingExpired(CACurrentMediaTime(),
                        self->_pending.arrival,self.lowLatency)) {
                    if (self->_pending.generation==self->_generation) {
                        self->_skipped++; self->_replaced++;
                    }
                    self->_pending=self->_nextPending;
                    self->_nextPending=nil;
                }
                next = self->_pending;
                self->_pending = self->_nextPending; self->_nextPending=nil;
                if (!next) { self->_busy = NO; break; }
            }
            if (next.generation == self.generation) [self processFrameGen:next];
        }}
    });
}

static void dispatch2D(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> pso, NSUInteger w, NSUInteger h) {
    [enc setComputePipelineState:pso];
    NSUInteger tw = MIN((NSUInteger)16, pso.threadExecutionWidth);
    NSUInteger th = MAX((NSUInteger)1, pso.maxTotalThreadsPerThreadgroup / tw);
    if (th > 16) th = 16;
    [enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}

static BOOL isNV12Format(OSType fmt) {
    return fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
           fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

static LVColorParams colorParamsForBuffer(CVPixelBufferRef p, int h, BOOL oled, BOOL hasHistory, float phase, BOOL strongAA) {
    OSType fmt = CVPixelBufferGetPixelFormatType(p);
    BOOL full = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                 fmt == kCVPixelFormatType_420YpCbCr8PlanarFullRange);
    BOOL is601 = NO;
    CFTypeRef matrix = CVBufferCopyAttachment(p, kCVImageBufferYCbCrMatrixKey, NULL);
    if (matrix) {
        is601 = CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4);
        CFRelease(matrix);
    } else {
        is601 = (h < 720);
    }
    LVColorParams cp = {
        .fullRange = full ? 1u : 0u,
        .bt601 = is601 ? 1u : 0u,
        .oledColors = oled ? 1u : 0u,
        .hasHistory = hasHistory ? 1u : 0u,
        .framePhase = phase,
        .strongAA = strongAA ? 1u : 0u
    };
    return cp;
}

- (BOOL)bindBuffer:(CVPixelBufferRef)p
          toPlane0:(id<MTLTexture> __autoreleasing *)tex0
            plane1:(id<MTLTexture> __autoreleasing *)tex1
           retain1:(CVMetalTextureRef *)ref0
           retain2:(CVMetalTextureRef *)ref1 {
    OSType fmt = CVPixelBufferGetPixelFormatType(p);
    int w = (int)CVPixelBufferGetWidth(p);
    int h = (int)CVPixelBufferGetHeight(p);
    if (isNV12Format(fmt)) {
        CVReturn r0 = CVMetalTextureCacheCreateTextureFromImage(NULL, _texCache, p, NULL, MTLPixelFormatR8Unorm, w, h, 0, ref0);
        CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(NULL, _texCache, p, NULL, MTLPixelFormatRG8Unorm, CVPixelBufferGetWidthOfPlane(p, 1), CVPixelBufferGetHeightOfPlane(p, 1), 1, ref1);
        if (r0 != kCVReturnSuccess || r1 != kCVReturnSuccess || !*ref0 || !*ref1) return NO;
        *tex0 = CVMetalTextureGetTexture(*ref0);
        *tex1 = CVMetalTextureGetTexture(*ref1);
        return (*tex0 && *tex1);
    } else if (fmt == kCVPixelFormatType_64RGBAHalf) {
        CVReturn r0 = CVMetalTextureCacheCreateTextureFromImage(NULL, _texCache, p, NULL, MTLPixelFormatRGBA16Float, w, h, 0, ref0);
        if (r0 != kCVReturnSuccess || !*ref0) return NO;
        *tex0 = CVMetalTextureGetTexture(*ref0);
        if (tex1) *tex1 = nil;
        return (*tex0 != nil);
    } else if (fmt == kCVPixelFormatType_32BGRA) {
        CVReturn r0 = CVMetalTextureCacheCreateTextureFromImage(NULL, _texCache, p, NULL, MTLPixelFormatBGRA8Unorm, w, h, 0, ref0);
        if (r0 != kCVReturnSuccess || !*ref0) return NO;
        *tex0 = CVMetalTextureGetTexture(*ref0);
        if (tex1) *tex1 = nil;
        return (*tex0 != nil);
    }
    return NO;
}

- (BOOL)prepareSpatial:(int)w height:(int)h outWidth:(int)ow outHeight:(int)oh {
    if (_spatial && _spatialIn.width == (NSUInteger)w && _spatialIn.height == (NSUInteger)h &&
        _spatialOut.width == (NSUInteger)ow && _spatialOut.height == (NSUInteger)oh) return YES;
    if (![MTLFXSpatialScalerDescriptor supportsDevice:_device] || ow < w || oh < h) return NO;
    MTLPixelFormat candidates[2] = {MTLPixelFormatRGBA16Float, MTLPixelFormatBGRA8Unorm};
    id<MTLFXSpatialScaler> scaler = nil;
    MTLPixelFormat chosenFmt = MTLPixelFormatBGRA8Unorm;
    for (int i = 0; i < 2; i++) {
        MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
        d.inputWidth = w; d.inputHeight = h;
        d.outputWidth = ow; d.outputHeight = oh;
        d.colorTextureFormat = candidates[i];
        d.outputTextureFormat = candidates[i];
        d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        scaler = [d newSpatialScalerWithDevice:_device];
        if (scaler) {
            chosenFmt = candidates[i];
            break;
        }
    }
    if (!scaler) return NO;
    _spatial = scaler;
    _spatialFmt = chosenFmt;
    _spatialIn = [self makeTex:w height:h format:chosenFmt
                         usage:_spatial.colorTextureUsage | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget];
    _spatialOut = [self makeTex:ow height:oh format:chosenFmt
                          usage:_spatial.outputTextureUsage | MTLTextureUsageShaderRead];
    return _spatialIn && _spatialOut;
}

- (BOOL)encodeSMAAFrom:(id<MTLTexture>)src to:(id<MTLTexture>)dst commandBuffer:(id<MTLCommandBuffer>)cb {
    if (!src || !dst || !_psoSMAAEdges || !_psoSMAAWeights || !_psoSMAABlend) return NO;
    int w = (int)src.width, h = (int)src.height;
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (!_smaaEdgesTex || (int)_smaaEdgesTex.width != w || (int)_smaaEdgesTex.height != h) {
        _smaaEdgesTex = [self makeTex:w height:h format:MTLPixelFormatRG8Unorm usage:rw];
    }
    if (!_smaaWeightsTex || (int)_smaaWeightsTex.width != w || (int)_smaaWeightsTex.height != h) {
        _smaaWeightsTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    }
    if (!_smaaEdgesTex || !_smaaWeightsTex) return NO;

    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return NO;
    [enc setTexture:src atIndex:0];
    [enc setTexture:_smaaEdgesTex atIndex:1];
    dispatch2D(enc, _psoSMAAEdges, w, h);
    [enc endEncoding];

    enc = [cb computeCommandEncoder];
    if (!enc) return NO;
    [enc setTexture:_smaaEdgesTex atIndex:0];
    [enc setTexture:_smaaWeightsTex atIndex:1];
    dispatch2D(enc, _psoSMAAWeights, w, h);
    [enc endEncoding];

    enc = [cb computeCommandEncoder];
    if (!enc) return NO;
    [enc setTexture:src atIndex:0];
    [enc setTexture:_smaaWeightsTex atIndex:1];
    [enc setTexture:dst atIndex:2];
    dispatch2D(enc, _psoSMAABlend, w, h);
    [enc endEncoding];
    return YES;
}

- (BOOL)encodeConvert:(CVPixelBufferRef)p
               toTex:(id<MTLTexture>)dst
          filterMode:(uint32_t)fm
          oledColors:(BOOL)oled
         cleanChroma:(BOOL)clean
       commandBuffer:(id<MTLCommandBuffer>)cb {
    if (!dst) return NO;
    int h = (int)CVPixelBufferGetHeight(p);
    CVMetalTextureRef r0 = NULL, r1 = NULL;
    id<MTLTexture> t0 = nil, t1 = nil;
    if (![self bindBuffer:p toPlane0:&t0 plane1:&t1 retain1:&r0 retain2:&r1]) {
        if (r0) CFRelease(r0); if (r1) CFRelease(r1);
        return NO;
    }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
        if (r0) CFRelease(r0);
        if (r1) CFRelease(r1);
    }];
    LVColorParams cp = colorParamsForBuffer(p, h, oled, NO, _framePhase, NO);
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return NO;
    if (isNV12Format(CVPixelBufferGetPixelFormatType(p))) {
        BOOL hasYClean = NO;
        if (clean) {
            if (CVPixelBufferGetWidth(p) < 1920 && _psoPrecleanY) {
                if (!_ultraY || _ultraY.width != t0.width || _ultraY.height != t0.height) {
                    _ultraY = [self makeTex:(int)t0.width height:(int)t0.height format:MTLPixelFormatR16Float
                                      usage:MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite];
                }
                if (_ultraY) {
                    [enc setTexture:t0 atIndex:0];
                    [enc setTexture:_ultraY atIndex:1];
                    dispatch2D(enc, _psoPrecleanY, _ultraY.width, _ultraY.height);
                    [enc endEncoding];
                    enc = [cb computeCommandEncoder];
                    if (!enc) return NO;
                    hasYClean = YES;
                }
            }
            if (_psoPrecleanUV) {
                if (!_ultraUV || _ultraUV.width != t1.width || _ultraUV.height != t1.height) {
                    _ultraUV = [self makeTex:(int)t1.width height:(int)t1.height format:MTLPixelFormatRG16Float
                                       usage:MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite];
                }
                if (_ultraUV) {
                    [enc setTexture:t0 atIndex:0];
                    [enc setTexture:t1 atIndex:1];
                    [enc setTexture:_ultraUV atIndex:2];
                    dispatch2D(enc, _psoPrecleanUV, _ultraUV.width, _ultraUV.height);
                    [enc endEncoding];
                    enc = [cb computeCommandEncoder];
                    if (!enc) return NO;
                    t1 = _ultraUV;
                }
            }
            if (hasYClean) t0 = _ultraY;
        }
        [enc setTexture:t0 atIndex:0];
        [enc setTexture:t1 atIndex:1];
        [enc setTexture:dst atIndex:2];
        [enc setBytes:&cp length:sizeof(cp) atIndex:0];
        [enc setBytes:&fm length:sizeof(fm) atIndex:1];
        dispatch2D(enc, _psoNV12ToRGBA, dst.width, dst.height);
    } else {
        [enc setTexture:t0 atIndex:0];
        [enc setTexture:dst atIndex:1];
        [enc setBytes:&cp length:sizeof(cp) atIndex:0];
        [enc setBytes:&fm length:sizeof(fm) atIndex:1];
        dispatch2D(enc, _psoRGBAToRGBA, dst.width, dst.height);
    }
    [enc endEncoding];
    return YES;
}

- (id<MTLTexture>)encodeMetalFXFromBuffer:(CVPixelBufferRef)p
                                 outWidth:(int)ow
                                outHeight:(int)oh
                                     smaa:(BOOL)smaa
                              cleanChroma:(BOOL)clean
                            commandBuffer:(id<MTLCommandBuffer>)cb {
    int w = (int)CVPixelBufferGetWidth(p);
    int h = (int)CVPixelBufferGetHeight(p);
    _usedSR=NO;
    if(self.videoSR && ow==1920 && oh==1080 && w==1280 && h==720) {
        if(!_sr)_sr=[LVVideoSR new];
        CVPixelBufferRef scaled=[_sr copyScaled:p];
        if(scaled) {
            [cb addCompletedHandler:^(id<MTLCommandBuffer> result){CVPixelBufferRelease(scaled);}];
            id<MTLTexture> dest=_ultra1080;
            if(smaa){
                if(!_smaaSrcTex || _smaaSrcTex.width!=ow || _smaaSrcTex.height!=oh)
                    _smaaSrcTex=[self makeTex:ow height:oh format:MTLPixelFormatRGBA16Float usage:MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite];
                dest=_smaaSrcTex;
            }
            if([self encodeConvert:scaled toTex:dest filterMode:0 oledColors:NO cleanChroma:NO commandBuffer:cb] &&
               (!smaa || [self encodeSMAAFrom:dest to:_ultra1080 commandBuffer:cb])){
                _usedSR=YES;
                return _ultra1080;
            }
        }
    }
    if (![self prepareSpatial:w height:h outWidth:ow outHeight:oh]) return nil;

    if (smaa && _psoSMAAEdges && _psoSMAAWeights && _psoSMAABlend) {
        if (!_smaaSrcTex || (int)_smaaSrcTex.width != w || (int)_smaaSrcTex.height != h) {
            MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            _smaaSrcTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
        }
        if (!_smaaSrcTex) return nil;
        if (![self encodeConvert:p toTex:_smaaSrcTex filterMode:2 oledColors:NO cleanChroma:clean commandBuffer:cb]) return nil;
        if (![self encodeSMAAFrom:_smaaSrcTex to:_spatialIn commandBuffer:cb]) return nil;
    } else {
        if (![self encodeConvert:p toTex:_spatialIn filterMode:2 oledColors:NO cleanChroma:clean commandBuffer:cb]) return nil;
    }

    _spatial.colorTexture = _spatialIn;
    _spatial.outputTexture = _spatialOut;
    [_spatial encodeToCommandBuffer:cb];
    return _spatialOut;
}

- (void)drawFrame:(LVImage *)frame drawable:(id<CAMetalDrawable>)providedDrawable {
    dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);

    if (![self encodeAndPresentFrame:frame drawable:providedDrawable]) {
        dispatch_semaphore_signal(_inFlight);
    }
}

- (BOOL)encodeAndPresentFrame:(LVImage *)frame drawable:(id<CAMetalDrawable>)providedDrawable {
    NSInteger mode = self.mode;
    BOOL oled = self.oledColors;
    BOOL smaa = self.smaaEnabled;
    if (frame.generation != _lastGeneration || mode != _lastMode) {
        _historyValid = NO;
        _historySeq = 0;
        _lastMode = mode;
        _lastGeneration = frame.generation;
        _qhdPressure=0; _capFG1080=NO;
    }

    _framePhase = fmodf(_framePhase + 1.0f, 64.0f);
    CVPixelBufferRef pixels = (__bridge CVPixelBufferRef)frame.pixels;
    int w = (int)CVPixelBufferGetWidth(pixels);
    int h = (int)CVPixelBufferGetHeight(pixels);
    NSString *actual = LVL(@"Linear", @"Линейный");

    id<MTLCommandBuffer> cb = [_commands commandBuffer];
    if (!cb) return NO;

    id<MTLTexture> presentTex = _frame1080;
    if (mode == LVUpscaleModeNative) {
        if (!_nativeTex || (int)_nativeTex.width != w || (int)_nativeTex.height != h) {
            MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
            _nativeTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
        }
        if (!_nativeTex) return NO;
        if (![self encodeConvert:pixels toTex:_nativeTex filterMode:0 oledColors:oled cleanChroma:NO commandBuffer:cb]) { [cb commit]; return NO; }
        presentTex = _nativeTex;
        actual = [NSString stringWithFormat:LVL(@"Original (%d×%d)", @"Оригинал (%d×%d)"), w, h];
    } else {
        CGSize drawSize = _surface.drawableSize;
        int estDW = MAX(1, (int)llround(drawSize.width));
        int estDH = MAX(1, (int)llround(drawSize.height));
        double estFit = MIN((double)estDW / w, (double)estDH / h);
        int estVW = MAX(1, (int)llround(w * estFit));
        int estVH = MAX(1, (int)llround(h * estFit));
        int targetW = MAX(kOutW, w);
        int targetH = MAX(kOutH, h);
        if (!(self.videoSR && w==1280 && h==720) && w <= kOutW && h <= kOutH && estVW >= 2300 && estVH >= 1290) {
            targetW = kQhdW;
            targetH = kQhdH;
        }
        if (![self ensureUltraTexturesWidth:targetW height:targetH]) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }

        id<MTLTexture> ultraIn = nil;
        BOOL usedSpatial = NO;
        if (w < targetW || h < targetH) {
            ultraIn = [self encodeMetalFXFromBuffer:pixels outWidth:targetW outHeight:targetH
                                               smaa:smaa cleanChroma:YES commandBuffer:cb];
            usedSpatial = (ultraIn != nil);
        }
        if (!ultraIn) {
            if (smaa && _psoSMAAEdges && _psoSMAAWeights && _psoSMAABlend) {
                if (!_smaaSrcTex || (int)_smaaSrcTex.width != w || (int)_smaaSrcTex.height != h) {
                    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                    _smaaSrcTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
                }
                if (!_smaaSrcTex) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
                if (![self encodeConvert:pixels toTex:_smaaSrcTex filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb]) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
                if (w == targetW && h == targetH) {
                    if (![self encodeSMAAFrom:_smaaSrcTex to:_ultra1080 commandBuffer:cb]) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
                } else {
                    if (![self encodeConvert:pixels toTex:_ultra1080 filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb]) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
                }
            } else if (![self encodeConvert:pixels toTex:_ultra1080 filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb]) {
                { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
            }
            ultraIn = _ultra1080;
        }

        BOOL needTAA = (w < targetW || h < targetH || smaa);
        uint32_t useTSR=self.temporalSR && usedSpatial && !_usedSR && smaa &&
            _psoSMAAEdges && _psoSMAAWeights && _psoSMAABlend && _psoMotion4x &&
            _spatialIn.width==w && _spatialIn.height==h;
        OSType histFormat=CVPixelBufferGetPixelFormatType((__bridge CVPixelBufferRef)frame.pixels);
        if (_priorTSR!=useTSR || _historyAA!=smaa || _historyW!=w || _historyH!=h || _historyFormat!=histFormat)
            _historyValid=NO;
        _priorTSR=useTSR; _historyAA=smaa; _historyW=w; _historyH=h; _historyFormat=histFormat;
        if(_priorSR!=(usedSpatial && _usedSR)) _historyValid=NO;
        _priorSR=usedSpatial && _usedSR;
        BOOL continuous = needTAA && _historyValid && frame.seq == _historySeq + 1;
        LVColorParams cp = colorParamsForBuffer(pixels, h, oled, continuous, _framePhase, smaa);
        id<MTLTexture> rcasIn = ultraIn;
        if (needTAA) {
            id<MTLTexture> prevHist = _historyTex[_historyIdx];
            id<MTLTexture> nextHist = _historyTex[_historyIdx ^ 1];
            if (smaa && continuous && _psoMotion4x && _motionTex) {
                id<MTLComputeCommandEncoder> mvEnc = [cb computeCommandEncoder];
                if (!mvEnc) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
                [mvEnc setTexture:ultraIn atIndex:0];
                [mvEnc setTexture:prevHist atIndex:1];
                [mvEnc setTexture:_motionTex atIndex:2];
                dispatch2D(mvEnc, _psoMotion4x, _motionTex.width, _motionTex.height);
                [mvEnc endEncoding];
            }
            id<MTLComputeCommandEncoder> taaEnc = [cb computeCommandEncoder];
            if (!taaEnc) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
            [taaEnc setTexture:ultraIn atIndex:0];
            [taaEnc setTexture:prevHist atIndex:1];
            [taaEnc setTexture:nextHist atIndex:2];
            [taaEnc setTexture:_motionTex atIndex:3];
            [taaEnc setTexture:(useTSR?_spatialIn:ultraIn) atIndex:4];
            [taaEnc setBytes:&useTSR length:sizeof(useTSR) atIndex:2];
            [taaEnc setBytes:&cp length:sizeof(cp) atIndex:0];
            [taaEnc setBytes:(float[4]){0} length:16 atIndex:1];
            dispatch2D(taaEnc, _psoUltraTAARGBA, targetW, targetH);
            [taaEnc endEncoding];
            rcasIn = nextHist;
            _historyIdx ^= 1;
            _historyValid = YES;
            _historySeq = frame.seq;
        } else {
            _historyValid = NO;
        }

        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (!enc) { [self discardIncompleteFrame:frame buffer:cb]; return NO; }
        [enc setTexture:rcasIn atIndex:0];
        [enc setTexture:_frame1080 atIndex:1];
        [enc setBytes:&cp length:sizeof(cp) atIndex:0];
        dispatch2D(enc, _psoUltraRCAS, targetW, targetH);
        [enc endEncoding];
        presentTex = _frame1080;

        NSString *smaaTag = useTSR ? @" + TSR+SMAA" : (smaa ? @" + TAA+SMAA" : @"");
        NSString *bitsTag = (usedSpatial && _spatialFmt != MTLPixelFormatRGBA16Float) ? @"MetalFX" : @"16-bit";
        actual = usedSpatial && _usedSR ? [NSString stringWithFormat:@"Apple Video SR 1080p%@ + RCAS",smaaTag] : usedSpatial
            ? [NSString stringWithFormat:@"Ultra M4 (%@%@ + MetalFX %dp + RCAS)", bitsTag, smaaTag, targetH]
            : (w == targetW && h == targetH
                ? [NSString stringWithFormat:@"Ultra M4 (16-bit%@ + 1080p 1:1 + RCAS)", smaaTag]
                : [NSString stringWithFormat:LVL(@"Ultra M4 (16-bit%@ + linear + RCAS)", @"Ultra M4 (16-bit%@ + линейный + RCAS)"), smaaTag]);
    }

    if (oled) actual = [actual stringByAppendingString:@" + OLED"];
    if (self.frameGenEnabled) actual = [actual stringByAppendingString:@" + FG bypass"];

    dispatch_semaphore_t inFlight = _inFlight;
    id<CAMetalDrawable> draw = providedDrawable ?: [_surface nextDrawable];
    if (!draw) {
        @synchronized(self){if(frame.synthetic) _late++; else { _skipped++;_noSurface++; }}
        [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
            (void)frame;
            dispatch_semaphore_signal(inFlight);
        }];
        [cb commit];
        return YES;
    }

    int dw = (int)draw.texture.width;
    int dh = (int)draw.texture.height;
    int ow = (int)presentTex.width;
    int oh = (int)presentTex.height;
    double fit = MIN((double)dw / ow, (double)dh / oh);
    int vw = MAX(1, (int)llround(ow * fit));
    int vh = MAX(1, (int)llround(oh * fit));
    int vx = MAX(0, (dw - vw) / 2);
    int vy = MAX(0, (dh - vh) / 2);

    LVPresentParams pp = {
        .rect = {(uint32_t)vx, (uint32_t)vy, (uint32_t)vw, (uint32_t)vh},
        .ditherAmp = (draw.texture.pixelFormat == MTLPixelFormatBGR10A2Unorm) ? (1.0f / 1023.0f) : (1.0f / 255.0f),
        .framePhase = _framePhase,
    };
    id<MTLComputeCommandEncoder> presEnc = [cb computeCommandEncoder];
    if (!presEnc) {
        @synchronized(self) { if (frame.synthetic) _late++; else _skipped++; }
        [cb addCompletedHandler:^(id<MTLCommandBuffer> result) {
            (void)frame;
            dispatch_semaphore_signal(inFlight);
        }];
        [cb commit];
        return YES;
    }
    [presEnc setTexture:presentTex atIndex:0];
    [presEnc setTexture:draw.texture atIndex:1];
    [presEnc setBytes:&pp length:sizeof(pp) atIndex:0];
    dispatch2D(presEnc, _psoPresent, dw, dh);
    [presEnc endEncoding];

    [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
        (void)frame;
        dispatch_semaphore_signal(inFlight);
    }];

    if (frame.generation != self.generation || (frame.synthetic && !self.frameGenEnabled)) {
        [cb commit];
        return YES;
    }

    [draw addPresentedHandler:^(id<MTLDrawable> shown) {
        @synchronized(self) {
            if (self->_generation != frame.generation || self->_mode != mode) return;
            if (shown.presentedTime<=0) {
                if (frame.synthetic) self->_late++;
                else {
                    self->_skipped++;
                    self->_notPresented++;
                    if (!self->_firstShown) self->_startupDrops++;
                }
                return;
            }
            double ms = 1000.0 * (shown.presentedTime - frame.arrival);
            if (ms < 0) return;
            if(self->_firstShown==0)self->_firstShown=shown.presentedTime;
            double interval=shown.presentedTime-self->_lastShown;
            if(self->_lastShown>0 && interval>0) {
                self->_stepBins[MIN(200L,lrint(interval*2000.))]++;
                double vsync=1./MAX(30.,self.refreshHz);
                if(interval>1.5*vsync) self->_gaps++;
                if(interval<.5*vsync) self->_shortGaps++;
            }
            self->_lastShown=shown.presentedTime;
            BOOL cut=frame.synthetic && frame.scene && ((const float *)frame.scene.contents)[3]>.5f;
            if(cut) self->_cuts++;
            else if(frame.synthetic) self->_generated++;
            else self->_real++;
            [self->_isGenerated addObject:@(cut ? 2 : (frame.synthetic ? 1 : 0))];
            [self->_presentTimes addObject:@(shown.presentedTime)];
            while (self->_presentTimes.count > 2 &&
                   (self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue) > 2.0) {
                [self->_presentTimes removeObjectAtIndex:0];
                [self->_isGenerated removeObjectAtIndex:0];
            }
            double fps = 0.0;
            if (self->_presentTimes.count >= 2) {
                double span = self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue;
                if (span > 0.005) fps = (double)(self->_presentTimes.count - 1) / span;
            }
            if (!frame.synthetic) self->_latencyBins[MIN(1000LL,llround(ms*2.0))]++;
            if (frame.synthetic) { /* Latencies are for originals only. */ } else if (self->_warmupMs < 0.0) {
                self->_warmupMs = ms;
            } else {
                [self->_times addObject:@(ms)];
                if (self->_times.count > 180) [self->_times removeObjectAtIndex:0];
            }

            self->_snapMode = mode;
            self->_snapAlgo = actual;
            self->_snapInW = w; self->_snapInH = h;
            self->_snapOutW = ow; self->_snapOutH = oh;
            self->_snapDrawW = dw; self->_snapDrawH = dh;
            self->_snapWarmupMs = self->_warmupMs;
            self->_snapFps = fps;
            self.currentFps = fps;
            self->_snapSkipped = self->_skipped;
            self->_snapCount = self->_times.count;

            if (shown.presentedTime - self->_lastStatsCalc >= 0.20 || self->_lastStatsCalc <= 0.0) {
                self->_lastStatsCalc = shown.presentedTime;
                double p50 = 0.0, p95 = 0.0;
                if (self->_times.count > 0) {
                    NSArray *s = [self->_times sortedArrayUsingSelector:@selector(compare:)];
                    p50 = [s[s.count / 2] doubleValue];
                    p95 = [s[(s.count - 1) * 95 / 100] doubleValue];
                }
                self->_snapP50 = p50;
                self->_snapP95 = p95;
                self.resolutionSummary = (w == ow && h == oh)
                    ? [NSString stringWithFormat:@"%d×%d", w, h]
                    : [NSString stringWithFormat:@"%d×%d→%d×%d", w, h, ow, oh];
                NSString *latPart = self->_times.count > 0
                    ? [NSString stringWithFormat:LVL(@"Mac p50 %.1f / p95 %.1f ms", @"Mac p50 %.1f / p95 %.1f мс"), p50, p95]
                    : LVL(@"Mac measuring…", @"Mac замер…");
                NSString *disp = self.displayInfo;
                NSString *dispSuffix = disp.length ? [NSString stringWithFormat:@" · %@", disp] : @"";
                self.details = [NSString stringWithFormat:LVL(@"In %d×%d → Out %d×%d · %@ · %.1f fps · drop %lu · warmup %.1f ms · %@%@", @"Вход %d×%d → выход %d×%d · %@ · %.1f к/с · пропуск %lu · прогрев %.1f мс · %@%@"),
                                w, h, ow, oh, actual, fps, (unsigned long)self->_skipped, self->_warmupMs, latPart, dispSuffix];
            }
        }
    }];

    [cb presentDrawable:draw];
    [cb commit];
    return YES;
}

- (NSDictionary *)metricsSnapshot {
    @synchronized(self) {
        if (_times.count > 0) {
            NSArray *s = [_times sortedArrayUsingSelector:@selector(compare:)];
            _snapP50 = [s[s.count / 2] doubleValue];
            _snapP95 = [s[(s.count - 1) * 95 / 100] doubleValue];
        }
        NSUInteger sum=0,p95=0,count=0;
        for(int i=0;i<=200;i++)count+=_stepBins[i];
        for(int i=0;i<=200;i++){sum+=_stepBins[i];if(sum>=.95*count){p95=i;break;}}
        NSUInteger run50=0,run95=0,nlat=0;
        for(int i=0;i<=1000;i++) nlat+=_latencyBins[i];
        NSUInteger accum=0;
        for(int i=0;i<=1000 && nlat;i++){
            accum+=_latencyBins[i];
            if(accum*2<nlat)run50=i+1;
            if(accum*20>=19*nlat){run95=i;break;}
        }
        NSUInteger mids=0,reals=0;
        for(NSNumber *k in _isGenerated){mids+=k.intValue==1;reals+=k.intValue==0;}
        NSUInteger irregular=0;
        double threshold=1.5/MAX(self.refreshHz,30.);
        for(NSUInteger i=1;i<_presentTimes.count;i++)
            irregular+=_presentTimes[i].doubleValue-_presentTimes[i-1].doubleValue>threshold;
        double scale=_isGenerated.count?_snapFps/_isGenerated.count:0;
        return @{
            @"mode": @(_snapMode),
            @"activeAlgorithm": _snapAlgo ?: @"",
            @"cameraMotion": @(self.cameraMotion),
            @"protectForeground": @(self.protectForeground),
            @"protectSight": @(self.protectSight),
            @"temporalSR": @(self.temporalSR),
            @"inputWidth": @(_snapInW),
            @"inputHeight": @(_snapInH),
            @"outputWidth": @(_snapOutW),
            @"outputHeight": @(_snapOutH),
            @"drawableWidth": @(_snapDrawW),
            @"drawableHeight": @(_snapDrawH),
            @"warmupMs": @(_snapWarmupMs),
            @"fps": @(_snapFps),
            @"elapsed": @(MAX(0.,_lastShown-_firstShown)),
            @"meanFps": @(_lastShown>_firstShown ? (_generated+_real+_cuts-1.)/(_lastShown-_firstShown) : 0.),
            @"originalFps": @(reals*scale), @"generatedFps": @(mids*scale),
            @"originals": @(_real), @"generated": @(_generated),
            @"discardedFG": @(_late), @"latencyYields": @(_yielded), @"sceneHolds": @(_cuts),
            @"gpuMs": @(self.frameGenEnabled ? self.gpuSeconds*1000 : 0),
            @"skipped": @(_skipped), @"startupUnshown":@(_startupDrops), @"recentGaps":@(irregular), @"replaced": @(_replaced), @"notPresented": @(_notPresented),
            @"noDrawable": @(_noSurface), @"gaps": @(_gaps), @"shortIntervals": @(_shortGaps),
            @"intervalP95Ms": @(p95*.5), @"intervalCount": @(count),
            @"p50Ms": @(_snapP50),
            @"p95Ms": @(_snapP95),
            @"runP50Ms": @(run50*.5), @"runP95Ms": @(run95*.5), @"runSamples": @(nlat),
            @"sampleCount": @(_snapCount)
        };
    }
}

@end
