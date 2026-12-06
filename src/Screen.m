#import "Screen.h"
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
"        for (int dx = -6; dx <= 6; dx++) {\n"
"            float3 sBuf[9];\n"
"            float srcMean = 0.0f;\n"
"            int idx = 0;\n"
"            for (int py = -1; py <= 1; py++) {\n"
"                for (int px = -1; px <= 1; px++) {\n"
"                    float3 lg = luma_grad(srcLuma, c + int2(px + dx, py + dy), dims);\n"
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
"    float sadGrid[5][5];\n"
"    int2 best = int2(0);\n"
"    float bestCost = 1e9f;\n"
"    for (int dy = -2; dy <= 2; dy++) {\n"
"        for (int dx = -2; dx <= 2; dx++) {\n"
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
"            float score = dot(abs(cQ - colour), float3(1.0f)) + radiusPenalty;\n"
"            if (score < bestScore) { bestScore = score; vec = cand.xy; }\n"
"        }\n"
"    }\n"
"    outFlow.write(float4(vec, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void fg_ui_mask(texture2d<float, access::read> prevLuma [[texture(0)]],\n"
"                       texture2d<float, access::read> currLuma [[texture(1)]],\n"
"                       texture2d<float, access::read> fwdFlow [[texture(2)]],\n"
"                       texture2d<float, access::read> prevMask [[texture(3)]],\n"
"                       texture2d<float, access::write> outMask [[texture(4)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outMask.get_width(), h = outMask.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(w, h);\n"
"    int2 c = int2(gid);\n"
"    float dLocal = 0.0f;\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            uint2 sp = uint2(clamp(c + int2(dx, dy), int2(0), dims - 1));\n"
"            dLocal = max(dLocal, abs(currLuma.read(sp).r - prevLuma.read(sp).r));\n"
"        }\n"
"    }\n"
"    float fNeigh = 0.0f;\n"
"    for (int dy = -4; dy <= 4; dy += 2) {\n"
"        for (int dx = -4; dx <= 4; dx += 2) {\n"
"            uint2 sp = uint2(clamp(c + int2(dx, dy), int2(0), dims - 1));\n"
"            fNeigh = max(fNeigh, length(fwdFlow.read(sp).xy));\n"
"        }\n"
"    }\n"
"    float prevConf = prevMask.read(gid).r;\n"
"    float conf = prevConf;\n"
"    if (dLocal < 0.032f && fNeigh > 0.75f) {\n"
"        conf = min(1.0f, prevConf + 0.35f);\n"
"    } else if (dLocal < 0.025f) {\n"
"        conf = prevConf * 0.92f;\n"
"    } else {\n"
"        conf = max(0.0f, prevConf - 0.35f);\n"
"    }\n"
"    outMask.write(float4(conf, 0.0f, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"kernel void fg_warp_rgba16f(texture2d<float, access::sample> prevTex [[texture(0)]],\n"
"                            texture2d<float, access::sample> currTex [[texture(1)]],\n"
"                            texture2d<float, access::sample> fwdFlow [[texture(2)]],\n"
"                            texture2d<float, access::sample> bwdFlow [[texture(3)]],\n"
"                            texture2d<float, access::sample> uiMask [[texture(4)]],\n"
"                            texture2d<float, access::write> outTex [[texture(5)]],\n"
"                            uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outTex.get_width(), h = outTex.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 fdims = float2(w, h);\n"
"    float2 invDims = 1.0f / fdims;\n"
"    float2 uv = (float2(gid) + 0.5f) * invDims;\n"
"    float3 cPrev0 = clamp(prevTex.sample(lin, uv).rgb, 0.0f, 1.0f);\n"
"    float3 cCurr0 = clamp(currTex.sample(lin, uv).rgb, 0.0f, 1.0f);\n"
"\n"
"    // Preserve static HUD, menus, text, and crosshairs (+ 1.5px fringe) completely untouched.\n"
"    float maxUi = uiMask.sample(lin, uv).r;\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2( 1.5f,  0.0f) * invDims).r);\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2(-1.5f,  0.0f) * invDims).r);\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2( 0.0f,  1.5f) * invDims).r);\n"
"    maxUi = max(maxUi, uiMask.sample(lin, uv + float2( 0.0f, -1.5f) * invDims).r);\n"
"    if (maxUi > 0.45f) {\n"
"        outTex.write(float4(cCurr0, 1.0f), gid);\n"
"        return;\n"
"    }\n"
"\n"
"    float2 fwd0 = fwdFlow.sample(lin, uv).xy * 2.0f;\n"
"    float2 bwd0 = bwdFlow.sample(lin, uv).xy * 2.0f;\n"
"    float fLen = length(fwd0);\n"
"    float bLen = length(bwd0);\n"
"    if (fLen < 0.35f && bLen < 0.35f) {\n"
"        outTex.write(float4(cCurr0, 1.0f), gid);\n"
"        return;\n"
"    }\n"
"    if (fLen > 160.0f) fwd0 *= (160.0f / fLen);\n"
"    if (bLen > 160.0f) bwd0 *= (160.0f / bLen);\n"
"\n"
"    float2 pos = float2(gid) + 0.5f;\n"
"    float2 v0 = 0.5f * (fwd0 - bwd0);\n"
"    float2 v1 = fwd0;\n"
"    float2 v2 = -bwd0;\n"
"    float2 v3 = fwdFlow.sample(lin, (pos - 0.5f * fwd0) * invDims).xy * 2.0f;\n"
"    float v3Len = length(v3);\n"
"    if (v3Len > 160.0f) v3 *= (160.0f / v3Len);\n"
"    float2 v4 = -bwdFlow.sample(lin, (pos - 0.5f * bwd0) * invDims).xy * 2.0f;\n"
"    float v4Len = length(v4);\n"
"    if (v4Len > 160.0f) v4 *= (160.0f / v4Len);\n"
"\n"
"    float2 cands[5] = { v0, v1, v2, v3, v4 };\n"
"    float3 bestP = cPrev0, bestC = cCurr0;\n"
"    float2 bestV = v0;\n"
"    float bestErr = 1e9f;\n"
"    for (int i = 0; i < 5; i++) {\n"
"        float2 vi = cands[i];\n"
"        float3 pI = clamp(prevTex.sample(lin, (pos + 0.5f * vi) * invDims).rgb, 0.0f, 1.0f);\n"
"        float3 cI = clamp(currTex.sample(lin, (pos - 0.5f * vi) * invDims).rgb, 0.0f, 1.0f);\n"
"        float err = length(pI - cI) + 0.0012f * length(vi);\n"
"        if (err < bestErr) {\n"
"            bestErr = err;\n"
"            bestP = pI;\n"
"            bestC = cI;\n"
"            bestV = vi;\n"
"        }\n"
"    }\n"
"\n"
"    float fbErr = length(fwd0 + bwd0);\n"
"    float matchTrust = (1.0f - smoothstep(0.08f, 0.24f, bestErr)) * (1.0f - smoothstep(3.0f, 8.0f, fbErr));\n"
"    float3 matchedRgb = mix(bestP, bestC, 0.5f);\n"
"    float2 pPos = pos + 0.5f * bestV;\n"
"    float2 cPos = pos - 0.5f * bestV;\n"
"    bool prevOob = (pPos.x < 0.0f || pPos.y < 0.0f || pPos.x > fdims.x || pPos.y > fdims.y);\n"
"    bool currOob = (cPos.x < 0.0f || cPos.y < 0.0f || cPos.x > fdims.x || cPos.y > fdims.y);\n"
"    if (prevOob && !currOob) { matchedRgb = bestC; matchTrust = 1.0f; }\n"
"    else if (currOob && !prevOob) { matchedRgb = bestP; matchTrust = 1.0f; }\n"
"    else if (prevOob && currOob) { matchedRgb = cCurr0; matchTrust = 0.0f; }\n"
"\n"
"    bool useCurrSide = (fLen <= bLen);\n"
"    float2 vBg = useCurrSide ? fwd0 : -bwd0;\n"
"    float3 disoccRgb = useCurrSide\n"
"        ? clamp(currTex.sample(lin, (pos - 0.5f * vBg) * invDims).rgb, 0.0f, 1.0f)\n"
"        : clamp(prevTex.sample(lin, (pos + 0.5f * vBg) * invDims).rgb, 0.0f, 1.0f);\n"
"    float3 outRgb = mix(disoccRgb, matchedRgb, matchTrust);\n"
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
"    outTex.write(float4(clamp(outRgb, 0.0f, 1.0f), 1.0f), gid);\n"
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
"    float bestSAD = 1e9f;\n"
"    for (int dy = -12; dy <= 12; dy += 4) {\n"
"        for (int dx = -12; dx <= 12; dx += 4) {\n"
"            float sad = 0.0f;\n"
"            int k = 0;\n"
"            for (int py = -2; py <= 2; py += 2) {\n"
"                for (int px = -2; px <= 2; px += 2) {\n"
"                    int2 sp = clamp(c + int2(px + dx, py + dy), int2(0), dims - 1);\n"
"                    sad += abs(patchL[k++] - smaa_luma(prevTex.read(uint2(sp)).rgb));\n"
"                }\n"
"            }\n"
"            if (sad < bestSAD) { bestSAD = sad; bestOff = int2(dx, dy); }\n"
"        }\n"
"    }\n"
"    int2 fineOff = bestOff;\n"
"    float fineSAD = bestSAD;\n"
"    for (int dy = -2; dy <= 2; dy++) {\n"
"        for (int dx = -2; dx <= 2; dx++) {\n"
"            int2 off = bestOff + int2(dx, dy);\n"
"            float sad = 0.0f;\n"
"            int k = 0;\n"
"            for (int py = -2; py <= 2; py += 2) {\n"
"                for (int px = -2; px <= 2; px += 2) {\n"
"                    int2 sp = clamp(c + int2(px, py) + off, int2(0), dims - 1);\n"
"                    sad += abs(patchL[k++] - smaa_luma(prevTex.read(uint2(sp)).rgb));\n"
"                }\n"
"            }\n"
"            if (sad < fineSAD) { fineSAD = sad; fineOff = off; }\n"
"        }\n"
"    }\n"
"    float2 mv = (fineSAD <= 0.18f * 9.0f) ? float2(fineOff) : float2(0.0f);\n"
"    outMotion.write(float4(mv, 0.0f, 1.0f), gid);\n"
"}\n"
"\n"
"inline float3 temporal_clamp_blend_mv(float3 curr, float3 m1, float3 m2,\n"
"                                      texture2d<float, access::sample> texHist,\n"
"                                      texture2d<float, access::sample> texMotion,\n"
"                                      uint2 gid, uint2 dims, constant LVColorParams &p) {\n"
"    if (!p.hasHistory) return curr;\n"
"    constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    float2 uv = (float2(gid) + 0.5f) / float2(dims);\n"
"    float2 mv = p.strongAA ? texMotion.sample(lin, uv).xy : float2(0.0f);\n"
"    float2 histUv = (float2(gid) + 0.5f + mv) / float2(dims);\n"
"    if (any(histUv < 0.0f) || any(histUv > 1.0f)) return curr;\n"
"    float3 histRgb = clamp(texHist.sample(lin, histUv).rgb, 0.0f, 1.0f);\n"
"    float3 currYcc = rgb_to_ycocg(curr);\n"
"    float3 histYcc = rgb_to_ycocg(histRgb);\n"
"    float3 var = max(float3(0.0f), m2 - m1 * m1);\n"
"    float3 sigma = sqrt(var);\n"
"    float3 d = abs(currYcc - histYcc);\n"
"    float motion = smoothstep(0.010f, 0.085f, max(d.x, max(d.y, d.z)));\n"
"    float gamma = p.strongAA ? mix(1.35f, 0.75f, motion) : mix(1.18f, 0.65f, motion);\n"
"    float3 minBox = m1 - gamma * sigma;\n"
"    float3 maxBox = m1 + gamma * sigma;\n"
"    float3 clampedHist = clamp(histYcc, minBox, maxBox);\n"
"    float maxAlpha = p.strongAA ? 0.56f : 0.24f;\n"
"    float minAlpha = p.strongAA ? 0.05f : 0.0f;\n"
"    float alpha = mix(maxAlpha, minAlpha, motion);\n"
"    return ycocg_to_rgb(mix(currYcc, clampedHist, alpha));\n"
"}\n"
"\n"
"kernel void ultra_taa_rgba_1080p(texture2d<float, access::read> inTex [[texture(0)]],\n"
"                                 texture2d<float, access::sample> texHist [[texture(1)]],\n"
"                                 texture2d<float, access::write> outHist [[texture(2)]],\n"
"                                 texture2d<float, access::sample> texMotion [[texture(3)]],\n"
"                                 constant LVColorParams &p [[buffer(0)]],\n"
"                                 uint2 gid [[thread_position_in_grid]]) {\n"
"    uint w = outHist.get_width(), h = outHist.get_height();\n"
"    if (gid.x >= w || gid.y >= h) return;\n"
"    int2 dims = int2(inTex.get_width(), inTex.get_height());\n"
"    float3 curr = float3(0.0f), m1 = float3(0.0f), m2 = float3(0.0f);\n"
"    for (int dy = -1; dy <= 1; dy++) {\n"
"        for (int dx = -1; dx <= 1; dx++) {\n"
"            int2 sp = clamp(int2(gid) + int2(dx, dy), int2(0), dims - 1);\n"
"            float3 s = clamp(inTex.read(uint2(sp)).rgb, 0.0f, 1.0f);\n"
"            if (dx == 0 && dy == 0) curr = s;\n"
"            float3 ycc = rgb_to_ycocg(s);\n"
"            m1 += ycc;\n"
"            m2 += ycc * ycc;\n"
"        }\n"
"    }\n"
"    m1 /= 9.0f; m2 /= 9.0f;\n"
"    float3 res = temporal_clamp_blend_mv(curr, m1, m2, texHist, texMotion, gid, uint2(w, h), p);\n"
"    outHist.write(float4(res, 1.0f), gid);\n"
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
"inline float catmull_w(float x) {\n"
"    float ax = abs(x);\n"
"    if (ax <= 1.0f) return (1.5f * ax - 2.5f) * ax * ax + 1.0f;\n"
"    if (ax < 2.0f) return ((-0.5f * ax + 2.5f) * ax - 4.0f) * ax + 2.0f;\n"
"    return 0.0f;\n"
"}\n"
"\n"
"inline float3 apply_triangular_dither(float3 rgb, uint2 gid, constant LVPresentParams &p) {\n"
"    if (p.ditherAmp <= 0.0f) return clamp(rgb, 0.0f, 1.0f);\n"
"    float n0 = ign_noise(gid, p.framePhase);\n"
"    float n1 = ign_noise(gid + uint2(17u, 31u), p.framePhase + 7.0f);\n"
"    return clamp(rgb + (n0 + n1 - 1.0f) * p.ditherAmp, 0.0f, 1.0f);\n"
"}\n"
"\n"
"kernel void present_1080p(texture2d<float, access::read> src1080 [[texture(0)]],\n"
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
"    float2 pos = (float2(local) + 0.5f) * float2(sw, sh) / float2(rect.zw) - 0.5f;\n"
"    if (rect.z < sw || rect.w < sh) {\n"
"        int x0 = clamp(int(floor(pos.x)), 0, int(sw) - 1);\n"
"        int y0 = clamp(int(floor(pos.y)), 0, int(sh) - 1);\n"
"        int x1 = min(x0 + 1, int(sw) - 1);\n"
"        int y1 = min(y0 + 1, int(sh) - 1);\n"
"        float fx = clamp(pos.x - float(x0), 0.0f, 1.0f);\n"
"        float fy = clamp(pos.y - float(y0), 0.0f, 1.0f);\n"
"        float3 c00 = src1080.read(uint2(x0, y0)).rgb;\n"
"        float3 c10 = src1080.read(uint2(x1, y0)).rgb;\n"
"        float3 c01 = src1080.read(uint2(x0, y1)).rgb;\n"
"        float3 c11 = src1080.read(uint2(x1, y1)).rgb;\n"
"        float3 rgb = mix(mix(c00, c10, fx), mix(c01, c11, fx), fy);\n"
"        dst.write(float4(apply_triangular_dither(rgb, gid, p), 1.0f), gid);\n"
"        return;\n"
"    }\n"
"    int2 base = int2(floor(pos));\n"
"    float2 f = pos - float2(base);\n"
"    int2 dims = int2(sw, sh);\n"
"    float3 sum = float3(0.0f);\n"
"    float wSum = 0.0f;\n"
"    for (int j = -1; j <= 2; j++) {\n"
"        float wy = catmull_w(float(j) - f.y);\n"
"        int sy = clamp(base.y + j, 0, dims.y - 1);\n"
"        for (int i = -1; i <= 2; i++) {\n"
"            float w = wy * catmull_w(float(i) - f.x);\n"
"            int sx = clamp(base.x + i, 0, dims.x - 1);\n"
"            sum += src1080.read(uint2(sx, sy)).rgb * w;\n"
"            wSum += w;\n"
"        }\n"
"    }\n"
"    dst.write(float4(apply_triangular_dither(sum / wSum, gid, p), 1.0f), gid);\n"
"}\n";

@interface LVImage : NSObject
@property(strong) id pixels;
@property uint64_t pts, seq;
@property double arrival;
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
    id<MTLComputePipelineState> _psoFGWarp;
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

    // 100% GPU Metal 5-level Zero-Mean Edge-Aegis Optical Flow + UI Mask + Warp FG 2x (Key 5)
    id<MTLTexture> _fgTex[2];
    id<MTLTexture> _fgLuma[2][5];
    id<MTLTexture> _fgFlowFwd[5];
    id<MTLTexture> _fgFlowBwd[5];
    id<MTLTexture> _fgFlowTmp[5];
    id<MTLTexture> _fgUiMask[2];
    id<MTLTexture> _fgRefinedTex;
    id<MTLTexture> _fgMidTex;
    int _fgIdx;
    int _fgMaskIdx;
    BOOL _fgHasPrev;
    int _fgWidth, _fgHeight;
    double _fgPrevArrival;
    double _fgAvgDt;
    uint64_t _fgPrevPts;
    NSUInteger _fgPrevGen;
    dispatch_source_t _fgTimer;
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
    LVImage *_pending;
    BOOL _busy;
    NSUInteger _skipped, _lastGeneration;
    NSInteger _lastMode;

    NSInteger _statsMode;
    NSUInteger _statsGeneration;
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
    if (frameGen) base = [base stringByAppendingString:@" · FrameGen 2×"];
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
        _work = dispatch_queue_create("LiteView.display", DISPATCH_QUEUE_SERIAL);
        _inFlight = dispatch_semaphore_create(2);
        _mode = LVUpscaleModeUltraM4;
        _smaaEnabled = YES;
        _lastMode = _mode;
        _statsMode = _mode;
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
        [self resetStatsLockedForMode:mode generation:_generation];
    }
}

- (NSInteger)mode {
    @synchronized(self) { return _mode; }
}

- (void)setOledColors:(BOOL)oledColors {
    @synchronized(self) {
        if (_oledColors == oledColors) return;
        _oledColors = oledColors;
        [self resetStatsLockedForMode:_mode generation:_generation];
    }
}

- (BOOL)oledColors {
    @synchronized(self) { return _oledColors; }
}

- (void)setSmaaEnabled:(BOOL)smaaEnabled {
    @synchronized(self) {
        if (_smaaEnabled == smaaEnabled) return;
        _smaaEnabled = smaaEnabled;
        [self resetStatsLockedForMode:_mode generation:_generation];
    }
}

- (BOOL)smaaEnabled {
    @synchronized(self) { return _smaaEnabled; }
}

- (void)setFrameGenEnabled:(BOOL)frameGenEnabled {
    @synchronized(self) {
        if (_frameGenEnabled == frameGenEnabled) return;
        _frameGenEnabled = frameGenEnabled;
        [self resetStatsLockedForMode:_mode generation:_generation];
    }
    dispatch_async(_work, ^{
        if (!frameGenEnabled) [self resetFrameGenState];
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
    _motionTex = [self makeTex:mw height:mh format:MTLPixelFormatRG16Float usage:rw];
    _ultraOutW = w;
    _ultraOutH = h;
    _historyValid = NO;
    return _ultra1080 && _frame1080 && _historyTex[0] && _historyTex[1] && _motionTex;
}

- (void)setGeneration:(NSUInteger)generation {
    @synchronized(self) {
        if (_generation == generation) return;
        _generation = generation;
        [self resetStatsLockedForMode:_mode generation:generation];
    }
}

- (NSUInteger)generation {
    @synchronized(self) { return _generation; }
}

- (void)resetStatsLockedForMode:(NSInteger)m generation:(NSUInteger)g {
    _statsMode = m;
    _statsGeneration = g;
    _skipped = 0;
    _warmupMs = -1.0;
    [_times removeAllObjects];
    [_presentTimes removeAllObjects];
    _snapMode = m;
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
    if (_fgTimer) { dispatch_source_cancel(_fgTimer); _fgTimer = nil; }
    if (_texCache) { CFRelease(_texCache); _texCache = NULL; }
    if (_colorSRGB) { CGColorSpaceRelease(_colorSRGB); _colorSRGB = NULL; }
}

- (void)resetFrameGenState {
    if (_fgTimer) {
        dispatch_source_cancel(_fgTimer);
        _fgTimer = nil;
    }
    _fgHasPrev = NO;
    _fgPrevArrival = 0.0;
    _fgAvgDt = 0.0;
    _fgPrevPts = 0;
}

- (BOOL)ensureFrameGenSessionWidth:(int)w height:(int)h {
    if (_fgTex[0] && _fgTex[1] && _fgMidTex && _fgWidth == w && _fgHeight == h &&
        _fgLuma[0][0] && _fgLuma[0][4] && _fgFlowFwd[0] && _fgFlowBwd[0] && _fgFlowTmp[0] &&
        _fgUiMask[0] && _fgUiMask[1] && _fgRefinedTex) {
        return YES;
    }
    [self resetFrameGenState];
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    _fgTex[0] = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _fgTex[1] = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    _fgMidTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    if (!_fgTex[0] || !_fgTex[1] || !_fgMidTex) return NO;

    int lw[5] = {MAX(1, (w + 1) / 2), MAX(1, (w + 3) / 4), MAX(1, (w + 7) / 8), MAX(1, (w + 15) / 16), MAX(1, (w + 31) / 32)};
    int lh[5] = {MAX(1, (h + 1) / 2), MAX(1, (h + 3) / 4), MAX(1, (h + 7) / 8), MAX(1, (h + 15) / 16), MAX(1, (h + 31) / 32)};
    for (int lvl = 0; lvl < 5; lvl++) {
        _fgLuma[0][lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatR16Float usage:rw];
        _fgLuma[1][lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatR16Float usage:rw];
        _fgFlowFwd[lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatRG16Float usage:rw];
        _fgFlowBwd[lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatRG16Float usage:rw];
        _fgFlowTmp[lvl] = [self makeTex:lw[lvl] height:lh[lvl] format:MTLPixelFormatRG16Float usage:rw];
        if (!_fgLuma[0][lvl] || !_fgLuma[1][lvl] || !_fgFlowFwd[lvl] || !_fgFlowBwd[lvl] || !_fgFlowTmp[lvl]) return NO;
    }
    _fgUiMask[0] = [self makeTex:lw[0] height:lh[0] format:MTLPixelFormatR16Float usage:rw];
    _fgUiMask[1] = [self makeTex:lw[0] height:lh[0] format:MTLPixelFormatR16Float usage:rw];
    _fgRefinedTex = [self makeTex:lw[0] height:lh[0] format:MTLPixelFormatRGBA16Float usage:rw];
    if (!_fgUiMask[0] || !_fgUiMask[1] || !_fgRefinedTex) return NO;

    _fgIdx = 0;
    _fgMaskIdx = 0;
    _fgHasPrev = NO;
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
    dispatch_semaphore_wait(_inFlight, DISPATCH_TIME_FOREVER);
    dispatch_semaphore_t inFlight = _inFlight;
    id<CAMetalDrawable> draw = [_surface nextDrawable];
    if (!draw) {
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
    [presEnc setTexture:tex atIndex:0];
    [presEnc setTexture:draw.texture atIndex:1];
    [presEnc setBytes:&pp length:sizeof(pp) atIndex:0];
    dispatch2D(presEnc, _psoPresent, dw, dh);
    [presEnc endEncoding];

    [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
        (void)frame;
        dispatch_semaphore_signal(inFlight);
    }];

    if (frame.generation != self.generation) {
        [cb commit];
        return YES;
    }

    [draw addPresentedHandler:^(id<MTLDrawable> shown) {
        if (shown.presentedTime <= 0 || self.generation != frame.generation || self.mode != mode) return;
        double ms = 1000.0 * (shown.presentedTime - frame.arrival);
        if (ms < 0) return;
        @synchronized(self) {
            if (self->_statsMode != mode || self->_statsGeneration != frame.generation) {
                [self resetStatsLockedForMode:mode generation:frame.generation];
            }
            [self->_presentTimes addObject:@(shown.presentedTime)];
            while (self->_presentTimes.count > 2 &&
                   (self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue) > 2.0) {
                [self->_presentTimes removeObjectAtIndex:0];
            }
            double fps = 0.0;
            if (self->_presentTimes.count >= 2) {
                double span = self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue;
                if (span > 0.005) fps = (double)(self->_presentTimes.count - 1) / span;
            }
            if (self->_warmupMs < 0.0) {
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

    [cb presentDrawable:draw];
    [cb commit];
    return YES;
}

- (void)processFrameGen:(LVImage *)frame {
    if (!self.frameGenEnabled || frame.generation != self.generation ||
        !_psoFGWarp || !_psoFGLumaDown2RGBA || !_psoFGLumaDown2 ||
        !_psoFGFlowCoarse || !_psoFGFlowRefine || !_psoFGFlowRefineHalf || !_psoFGUiMask) {
        [self resetFrameGenState];
        [self drawFrame:frame drawable:nil];
        return;
    }

    if (_fgTimer) {
        dispatch_source_cancel(_fgTimer);
        _fgTimer = nil;
    }

    if (_texCache) CVMetalTextureCacheFlush(_texCache, 0);
    NSInteger mode = self.mode;
    BOOL oled = self.oledColors;
    BOOL smaa = self.smaaEnabled;
    if (frame.generation != _lastGeneration || mode != _lastMode) {
        _historyValid = NO;
        _historySeq = 0;
        _lastMode = mode;
        _lastGeneration = frame.generation;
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
        if (w <= kOutW && h <= kOutH && estVW >= 2300 && estVH >= 1290) {
            targetW = kQhdW;
            targetH = kQhdH;
        }
    }

    if (![self ensureFrameGenSessionWidth:targetW height:targetH]) {
        [self resetFrameGenState];
        [self drawFrame:frame drawable:nil];
        return;
    }

    int currIdx = _fgIdx;
    int prevIdx = currIdx ^ 1;
    id<MTLTexture> currTex = _fgTex[currIdx];
    id<MTLTexture> prevTex = _fgTex[prevIdx];

    // 1. Render full quality (MetalFX + TAA+SMAA + RCAS + OLED) directly into currTex (RGBA16Float).
    _framePhase = fmodf(_framePhase + 1.0f, 64.0f);
    id<MTLCommandBuffer> cb = [_commands commandBuffer];
    if (!cb) { [self drawFrame:frame drawable:nil]; return; }

    NSString *actual = LVL(@"Linear", @"Линейный");
    if (mode == LVUpscaleModeNative) {
        [self encodeConvert:raw toTex:currTex filterMode:0 oledColors:oled cleanChroma:NO commandBuffer:cb];
        actual = [NSString stringWithFormat:LVL(@"Original (%d×%d)", @"Оригинал (%d×%d)"), w, h];
    } else {
        if (![self ensureUltraTexturesWidth:targetW height:targetH]) {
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
                [self encodeConvert:raw toTex:_ultra1080 filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb];
                ultraIn = _ultra1080;
            }
        }
        BOOL needTAA = (w < targetW || h < targetH || smaa);
        BOOL continuous = needTAA && _historyValid && (frame.seq == _historySeq + 1);
        LVColorParams cp = colorParamsForBuffer(raw, h, oled, continuous, _framePhase, smaa);
        id<MTLTexture> rcasIn = ultraIn;
        if (needTAA) {
            id<MTLTexture> prevHist = _historyTex[_historyIdx];
            id<MTLTexture> nextHist = _historyTex[_historyIdx ^ 1];
            if (smaa && continuous && _psoMotion4x && _motionTex) {
                id<MTLComputeCommandEncoder> mvEnc = [cb computeCommandEncoder];
                [mvEnc setTexture:ultraIn atIndex:0];
                [mvEnc setTexture:prevHist atIndex:1];
                [mvEnc setTexture:_motionTex atIndex:2];
                dispatch2D(mvEnc, _psoMotion4x, _motionTex.width, _motionTex.height);
                [mvEnc endEncoding];
            }
            id<MTLComputeCommandEncoder> taaEnc = [cb computeCommandEncoder];
            [taaEnc setTexture:ultraIn atIndex:0];
            [taaEnc setTexture:prevHist atIndex:1];
            [taaEnc setTexture:nextHist atIndex:2];
            [taaEnc setTexture:_motionTex atIndex:3];
            [taaEnc setBytes:&cp length:sizeof(cp) atIndex:0];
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
        [enc setTexture:rcasIn atIndex:0];
        [enc setTexture:currTex atIndex:1];
        [enc setBytes:&cp length:sizeof(cp) atIndex:0];
        dispatch2D(enc, _psoUltraRCAS, targetW, targetH);
        [enc endEncoding];

        NSString *smaaTag = smaa ? @" + TAA+SMAA" : @"";
        NSString *bitsTag = (usedSpatial && _spatialFmt != MTLPixelFormatRGBA16Float) ? @"MetalFX" : @"16-bit";
        actual = usedSpatial
            ? [NSString stringWithFormat:@"Ultra M4 (%@%@ + MetalFX %dp + RCAS)", bitsTag, smaaTag, targetH]
            : (w == targetW && h == targetH
                ? [NSString stringWithFormat:@"Ultra M4 (16-bit%@ + 1080p 1:1 + RCAS)", smaaTag]
                : [NSString stringWithFormat:LVL(@"Ultra M4 (16-bit%@ + linear + RCAS)", @"Ultra M4 (16-bit%@ + линейный + RCAS)"), smaaTag]);
    }
    if (oled) actual = [actual stringByAppendingString:@" + OLED"];
    actual = [actual stringByAppendingString:@" + Veyra Edge-Aegis FG 2×"];

    // 2. Build 5-level luma pyramid (1/2, 1/4, 1/8, 1/16, 1/32) for currIdx in the SAME command buffer.
    id<MTLComputeCommandEncoder> pyrEnc = [cb computeCommandEncoder];
    [pyrEnc setTexture:currTex atIndex:0];
    [pyrEnc setTexture:_fgLuma[currIdx][0] atIndex:1];
    dispatch2D(pyrEnc, _psoFGLumaDown2RGBA, _fgLuma[currIdx][0].width, _fgLuma[currIdx][0].height);
    for (int lvl = 1; lvl < 5; lvl++) {
        [pyrEnc setTexture:_fgLuma[currIdx][lvl - 1] atIndex:0];
        [pyrEnc setTexture:_fgLuma[currIdx][lvl] atIndex:1];
        dispatch2D(pyrEnc, _psoFGLumaDown2, _fgLuma[currIdx][lvl].width, _fgLuma[currIdx][lvl].height);
    }

    double dt = frame.arrival - _fgPrevArrival;
    BOOL canInterp = (_fgHasPrev && _fgPrevGen == frame.generation && dt >= 0.008 && dt <= 0.12);
    double pacedDt = dt;
    if (canInterp) {
        _fgAvgDt = (_fgAvgDt > 0.0) ? (_fgAvgDt * 0.7 + dt * 0.3) : dt;
        pacedDt = fmin(fmax(_fgAvgDt, 0.012), 0.066);
        // Coarse-to-fine 1/32 -> 1/16 -> 1/8 -> 1/4 bidirectional flow + median9 + Veyra FlowRefine/FlowFill.
        BOOL useVeyra = (_psoFGVeyraRefine != nil && _psoFGVeyraFill != nil && _fgRefinedTex != nil);
        id<MTLTexture> fwdOut[5];
        id<MTLTexture> bwdOut[5];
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
            [pyrEnc setTexture:currTex atIndex:1];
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
            [pyrEnc setTexture:prevTex atIndex:1];
            [pyrEnc setTexture:_fgFlowBwd[0] atIndex:2];
            dispatch2D(pyrEnc, _psoFGVeyraFill, fw, fh);
            bwdOut[0] = _fgFlowBwd[0];
        }

        int nextMask = _fgMaskIdx ^ 1;
        [pyrEnc setTexture:_fgLuma[prevIdx][0] atIndex:0];
        [pyrEnc setTexture:_fgLuma[currIdx][0] atIndex:1];
        [pyrEnc setTexture:fwdOut[0] atIndex:2];
        [pyrEnc setTexture:_fgUiMask[_fgMaskIdx] atIndex:3];
        [pyrEnc setTexture:_fgUiMask[nextMask] atIndex:4];
        dispatch2D(pyrEnc, _psoFGUiMask, _fgUiMask[0].width, _fgUiMask[0].height);
        _fgMaskIdx = nextMask;

        [pyrEnc setTexture:prevTex atIndex:0];
        [pyrEnc setTexture:currTex atIndex:1];
        [pyrEnc setTexture:fwdOut[0] atIndex:2];
        [pyrEnc setTexture:bwdOut[0] atIndex:3];
        [pyrEnc setTexture:_fgUiMask[_fgMaskIdx] atIndex:4];
        [pyrEnc setTexture:_fgMidTex atIndex:5];
        dispatch2D(pyrEnc, _psoFGWarp, targetW, targetH);
        [pyrEnc endEncoding];

        LVImage *midImg = [LVImage new];
        midImg.pts = (_fgPrevPts + frame.pts) / 2;
        midImg.seq = frame.seq;
        midImg.arrival = frame.arrival;
        midImg.generation = frame.generation;
        [self presentTexture:_fgMidTex commandBuffer:cb frame:midImg inW:w inH:h outW:targetW outH:targetH actual:actual mode:mode];

        LVImage *realImg = [LVImage new];
        realImg.pts = frame.pts;
        realImg.seq = frame.seq;
        realImg.arrival = frame.arrival + pacedDt * 0.5;
        realImg.generation = frame.generation;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _work);
        uint64_t delayNs = (uint64_t)llround(pacedDt * 0.5 * (double)NSEC_PER_SEC);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs), DISPATCH_TIME_FOREVER, 1000000ULL);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{
            LVScreen *strong = weakSelf;
            if (strong && strong->_fgTimer == timer) strong->_fgTimer = nil;
            dispatch_source_cancel(timer);
            if (strong && realImg.generation == strong.generation && strong.frameGenEnabled) {
                id<MTLCommandBuffer> realCb = [strong->_commands commandBuffer];
                if (realCb) {
                    [strong presentTexture:currTex commandBuffer:realCb frame:realImg inW:w inH:h outW:targetW outH:targetH actual:actual mode:mode];
                }
            }
        });
        _fgTimer = timer;
        dispatch_resume(timer);
    } else {
        [pyrEnc endEncoding];
        [self presentTexture:currTex commandBuffer:cb frame:frame inW:w inH:h outW:targetW outH:targetH actual:actual mode:mode];
    }

    _fgIdx ^= 1;
    _fgHasPrev = YES;
    _fgPrevArrival = frame.arrival;
    _fgPrevPts = frame.pts;
    _fgPrevGen = frame.generation;
}

- (void)submit:(CVPixelBufferRef)buffer pts:(uint64_t)pts sequence:(uint64_t)seq arrival:(double)arrival generation:(NSUInteger)gen {
    if (!_device || !_psoPresent || gen != self.generation) return;
    LVImage *frame = [LVImage new];
    frame.pixels = (__bridge id)buffer;
    frame.pts = pts; frame.seq = seq; frame.arrival = arrival; frame.generation = gen;
    @synchronized(self) {
        if (_pending) _skipped++;
        _pending = frame;
        if (_busy) return;
        _busy = YES;
    }
    dispatch_async(_work, ^{
        while (YES) { @autoreleasepool {
            LVImage *next;
            @synchronized(self) {
                next = self->_pending;
                self->_pending = nil;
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
        _smaaEdgesTex = [self makeTex:w height:h format:MTLPixelFormatRG16Float usage:rw];
    }
    if (!_smaaWeightsTex || (int)_smaaWeightsTex.width != w || (int)_smaaWeightsTex.height != h) {
        _smaaWeightsTex = [self makeTex:w height:h format:MTLPixelFormatRGBA16Float usage:rw];
    }
    if (!_smaaEdgesTex || !_smaaWeightsTex) return NO;

    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setTexture:src atIndex:0];
    [enc setTexture:_smaaEdgesTex atIndex:1];
    dispatch2D(enc, _psoSMAAEdges, w, h);
    [enc endEncoding];

    enc = [cb computeCommandEncoder];
    [enc setTexture:_smaaEdgesTex atIndex:0];
    [enc setTexture:_smaaWeightsTex atIndex:1];
    dispatch2D(enc, _psoSMAAWeights, w, h);
    [enc endEncoding];

    enc = [cb computeCommandEncoder];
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
    LVColorParams cp = colorParamsForBuffer(p, h, oled, NO, _framePhase, NO);
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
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
    [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
        if (r0) CFRelease(r0);
        if (r1) CFRelease(r1);
    }];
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
    if (_texCache) CVMetalTextureCacheFlush(_texCache, 0);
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
        [self encodeConvert:pixels toTex:_nativeTex filterMode:0 oledColors:oled cleanChroma:NO commandBuffer:cb];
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
        if (w <= kOutW && h <= kOutH && estVW >= 2300 && estVH >= 1290) {
            targetW = kQhdW;
            targetH = kQhdH;
        }
        if (![self ensureUltraTexturesWidth:targetW height:targetH]) return NO;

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
                if (!_smaaSrcTex) return NO;
                if (![self encodeConvert:pixels toTex:_smaaSrcTex filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb]) return NO;
                if (w == targetW && h == targetH) {
                    if (![self encodeSMAAFrom:_smaaSrcTex to:_ultra1080 commandBuffer:cb]) return NO;
                } else {
                    if (![self encodeConvert:pixels toTex:_ultra1080 filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb]) return NO;
                }
            } else if (![self encodeConvert:pixels toTex:_ultra1080 filterMode:0 oledColors:NO cleanChroma:YES commandBuffer:cb]) {
                return NO;
            }
            ultraIn = _ultra1080;
        }

        BOOL needTAA = (w < targetW || h < targetH || smaa);
        BOOL continuous = needTAA && _historyValid && frame.seq == _historySeq + 1;
        LVColorParams cp = colorParamsForBuffer(pixels, h, oled, continuous, _framePhase, smaa);
        id<MTLTexture> rcasIn = ultraIn;
        if (needTAA) {
            id<MTLTexture> prevHist = _historyTex[_historyIdx];
            id<MTLTexture> nextHist = _historyTex[_historyIdx ^ 1];
            if (smaa && continuous && _psoMotion4x && _motionTex) {
                id<MTLComputeCommandEncoder> mvEnc = [cb computeCommandEncoder];
                [mvEnc setTexture:ultraIn atIndex:0];
                [mvEnc setTexture:prevHist atIndex:1];
                [mvEnc setTexture:_motionTex atIndex:2];
                dispatch2D(mvEnc, _psoMotion4x, _motionTex.width, _motionTex.height);
                [mvEnc endEncoding];
            }
            id<MTLComputeCommandEncoder> taaEnc = [cb computeCommandEncoder];
            [taaEnc setTexture:ultraIn atIndex:0];
            [taaEnc setTexture:prevHist atIndex:1];
            [taaEnc setTexture:nextHist atIndex:2];
            [taaEnc setTexture:_motionTex atIndex:3];
            [taaEnc setBytes:&cp length:sizeof(cp) atIndex:0];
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
        [enc setTexture:rcasIn atIndex:0];
        [enc setTexture:_frame1080 atIndex:1];
        [enc setBytes:&cp length:sizeof(cp) atIndex:0];
        dispatch2D(enc, _psoUltraRCAS, targetW, targetH);
        [enc endEncoding];
        presentTex = _frame1080;

        NSString *smaaTag = smaa ? @" + TAA+SMAA" : @"";
        NSString *bitsTag = (usedSpatial && _spatialFmt != MTLPixelFormatRGBA16Float) ? @"MetalFX" : @"16-bit";
        actual = usedSpatial
            ? [NSString stringWithFormat:@"Ultra M4 (%@%@ + MetalFX %dp + RCAS)", bitsTag, smaaTag, targetH]
            : (w == targetW && h == targetH
                ? [NSString stringWithFormat:@"Ultra M4 (16-bit%@ + 1080p 1:1 + RCAS)", smaaTag]
                : [NSString stringWithFormat:LVL(@"Ultra M4 (16-bit%@ + linear + RCAS)", @"Ultra M4 (16-bit%@ + линейный + RCAS)"), smaaTag]);
    }

    if (oled) actual = [actual stringByAppendingString:@" + OLED"];
    if (self.frameGenEnabled) actual = [actual stringByAppendingString:@" + FG 2×"];

    dispatch_semaphore_t inFlight = _inFlight;
    id<CAMetalDrawable> draw = providedDrawable ?: [_surface nextDrawable];
    if (!draw) {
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
    [presEnc setTexture:presentTex atIndex:0];
    [presEnc setTexture:draw.texture atIndex:1];
    [presEnc setBytes:&pp length:sizeof(pp) atIndex:0];
    dispatch2D(presEnc, _psoPresent, dw, dh);
    [presEnc endEncoding];

    [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
        (void)frame;
        dispatch_semaphore_signal(inFlight);
    }];

    if (frame.generation != self.generation) {
        [cb commit];
        return YES;
    }

    [draw addPresentedHandler:^(id<MTLDrawable> shown) {
        if (shown.presentedTime <= 0 || self.generation != frame.generation || self.mode != mode) return;
        double ms = 1000.0 * (shown.presentedTime - frame.arrival);
        if (ms < 0) return;
        @synchronized(self) {
            if (self->_statsMode != mode || self->_statsGeneration != frame.generation) {
                [self resetStatsLockedForMode:mode generation:frame.generation];
            }
            [self->_presentTimes addObject:@(shown.presentedTime)];
            while (self->_presentTimes.count > 2 &&
                   (self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue) > 2.0) {
                [self->_presentTimes removeObjectAtIndex:0];
            }
            double fps = 0.0;
            if (self->_presentTimes.count >= 2) {
                double span = self->_presentTimes.lastObject.doubleValue - self->_presentTimes.firstObject.doubleValue;
                if (span > 0.005) fps = (double)(self->_presentTimes.count - 1) / span;
            }
            if (self->_warmupMs < 0.0) {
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
        return @{
            @"mode": @(_snapMode),
            @"activeAlgorithm": _snapAlgo ?: @"",
            @"inputWidth": @(_snapInW),
            @"inputHeight": @(_snapInH),
            @"outputWidth": @(_snapOutW),
            @"outputHeight": @(_snapOutH),
            @"drawableWidth": @(_snapDrawW),
            @"drawableHeight": @(_snapDrawH),
            @"warmupMs": @(_snapWarmupMs),
            @"fps": @(_snapFps),
            @"skipped": @(_snapSkipped),
            @"p50Ms": @(_snapP50),
            @"p95Ms": @(_snapP95),
            @"sampleCount": @(_snapCount)
        };
    }
}

@end
