import Foundation

/// The Metal shader of the projection renderer, compiled from this string the first time a projected video opens (nothing is compiled, loaded or
/// kept while videos are flat). One full-screen triangle; the fragment function finds, for every pixel, which spot of the decoded frame the viewer
/// is looking at, reads the frame's own YCbCr planes there, converts them with the frame's matrix and range, and passes the result on in the
/// frame's own primaries and transfer function, so what the layer is tagged with (PQ, HLG, BT.709 …) matches what is drawn. Only the 3D glasses
/// modes go through linear light (decode, mix, encode again).
enum ProjectionShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        float4 rot0;          // rows of the view rotation (xyz used)
        float4 rot1;
        float4 rot2;
        float2 tanHalf;       // x: tan(horizontal half field of view) of ONE eye's picture, y: tan(vertical half field of view)
        float2 frameSize;     // decoded frame in pixels
        uint kind;            // 0 flat, 1 equirect 360, 2 equirect 180, 3 cubemap, 4 fisheye 180, 5 little planet (equirect 360 seen as a stereographic planet)
        uint layout;          // 0 mono, 1 side by side, 2 top and bottom, 3 two separate views (textures 0/1 left, 2/3 right)
        uint view;            // 0 left, 1 right, 2 red/cyan, 3 green/magenta, 4 side by side, 5 top and bottom
        uint swapEyes;
        uint transfer;        // 0 gamma, 1 PQ, 2 HLG
        uint matrixKind;      // 0 BT.601, 1 BT.709, 2 BT.2020
        uint bits;            // 8, 10 (in the top of 16) or 16
        uint fullRange;
        uint isRGB;           // one BGRA plane
        uint cubeColumns;     // cubemap sheet: faces across and down (3x2, 6x1 or 1x6)
        uint cubeRows;
        uint pad2;
    };

    struct VOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VOut projVertex(uint vid [[vertex_id]]) {
        float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);
        VOut o;
        o.position = float4(p, 0.0, 1.0);
        o.uv = float2((p.x + 1.0) * 0.5, (1.0 - p.y) * 0.5);
        return o;
    }

    constant float PI = 3.14159265358979;

    static float3 yuvToRGB(float y, float2 cbcr, constant Params& p) {
        // 65535 / 64 for 10 bits held in the top of 16.
        float code = (p.bits == 10) ? 1023.984 : (p.bits == 16 ? 65535.0 : 255.0);
        float yc = y * code, cb = cbcr.x * code, cr = cbcr.y * code;
        float unit = (p.bits == 16) ? 256.0 : (p.bits == 10 ? 4.0 : 1.0);
        float maxCode = 256.0 * unit - 1.0, mid = 128.0 * unit;
        float yn, cbn, crn;
        if (p.fullRange != 0) { yn = yc / maxCode; cbn = (cb - mid) / maxCode; crn = (cr - mid) / maxCode; }
        else { yn = (yc - 16.0 * unit) / (219.0 * unit); cbn = (cb - mid) / (224.0 * unit); crn = (cr - mid) / (224.0 * unit); }
        float kr, kb;
        if (p.matrixKind == 0) { kr = 0.299; kb = 0.114; }
        else if (p.matrixKind == 2) { kr = 0.2627; kb = 0.0593; }
        else { kr = 0.2126; kb = 0.0722; }
        float kg = 1.0 - kr - kb;
        float r = yn + 2.0 * (1.0 - kr) * crn;
        float b = yn + 2.0 * (1.0 - kb) * cbn;
        float g = (yn - kr * r - kb * b) / kg;
        return float3(r, g, b);
    }

    // The part of the frame one eye owns, as (x, y, w, h) in 0...1 of the frame.
    static float4 eyeRect(uint layout, uint eye, uint swapEyes) {
        uint e = swapEyes != 0 ? 1 - eye : eye;
        if (layout == 1) return float4(0.5 * float(e), 0.0, 0.5, 1.0);
        if (layout == 2) return float4(0.0, 0.5 * float(e), 1.0, 0.5);
        return float4(0.0, 0.0, 1.0, 1.0);
    }

    // Where a direction lands in one eye's picture (0...1); ok is false for the part of the sphere a 180 degree picture does not hold.
    static float2 mapDirection(float3 d, uint kind, constant float4* faces, float2 grid, thread bool& ok) {
        ok = true;
        d = normalize(d);
        if (kind == 1 || kind == 2) {
            float lon = atan2(d.x, d.z);
            float lat = asin(clamp(d.y, -1.0, 1.0));
            float u = (kind == 1) ? 0.5 + lon / (2.0 * PI) : 0.5 + lon / PI;
            if (kind == 2 && abs(lon) > 0.5 * PI) ok = false;
            return float2(u, 0.5 - lat / PI);
        }
        if (kind == 4) {
            float theta = acos(clamp(d.z, -1.0, 1.0));
            float r = theta / (0.5 * PI);
            if (r > 1.0) ok = false;
            float phi = atan2(d.y, d.x);
            return float2(0.5 + 0.5 * r * cos(phi), 0.5 - 0.5 * r * sin(phi));
        }
        // Cubemap: the face is the axis the direction is closest to; faces[i * 3 + 0..2] = normal, image-right, image-up.
        float3 ad = abs(d);
        uint face;
        if (ad.x >= ad.y && ad.x >= ad.z) face = d.x >= 0.0 ? 0 : 1;
        else if (ad.y >= ad.z) face = d.y >= 0.0 ? 2 : 3;
        else face = d.z >= 0.0 ? 4 : 5;
        float3 n = faces[face * 3 + 0].xyz, a = faces[face * 3 + 1].xyz, b = faces[face * 3 + 2].xyz;
        float k = dot(d, n);
        float s = dot(d, a) / k, t = dot(d, b) / k;
        float fu = clamp(0.5 + 0.5 * s, 0.0, 1.0), fv = clamp(0.5 - 0.5 * t, 0.0, 1.0);
        // The 3x2 sheet, three faces across; columns and rows of each face come from the layout table (faces[18 + face].xy).
        float2 cell = faces[18 + face].xy;
        return float2((cell.x + fu) / grid.x, (cell.y + fv) / grid.y);
    }

    static float3 fetchRGB(texture2d<float> t0, texture2d<float> t1, sampler s, float2 uv, constant Params& p) {
        if (p.isRGB != 0) return t0.sample(s, uv).rgb;
        float y = t0.sample(s, uv).r;
        float2 c = t1.sample(s, uv).rg;
        return yuvToRGB(y, c, p);
    }

    // Transfer functions: encoded signal 0...1 <-> linear light 0...1 (PQ: of 10 000 nits; HLG: scene light).
    static float3 toLinear(float3 e, uint transfer) {
        e = clamp(e, 0.0, 1.0);
        if (transfer == 1) {
            float3 np = pow(e, 1.0 / 78.84375);
            return pow(max(np - 0.8359375, 0.0) / (18.8515625 - 18.6875 * np), 1.0 / 0.1593017578125);
        }
        if (transfer == 2) {
            float3 lo = e * e / 3.0;
            float3 hi = (exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12.0;
            return select(hi, lo, e <= 0.5);
        }
        return pow(e, 2.2);
    }

    static float3 toEncoded(float3 l, uint transfer) {
        l = clamp(l, 0.0, 1.0);
        if (transfer == 1) {
            float3 ym = pow(l, 0.1593017578125);
            return pow((0.8359375 + 18.8515625 * ym) / (1.0 + 18.6875 * ym), 78.84375);
        }
        if (transfer == 2) {
            float3 lo = sqrt(3.0 * l);
            float3 hi = 0.17883277 * log(max(12.0 * l - 0.28466892, 1e-6)) + 0.55991073;
            return select(hi, lo, l <= (1.0 / 12.0));
        }
        return pow(l, 1.0 / 2.2);
    }

    static float3 eyeColor(uint eye, float2 local, constant Params& p, constant float4* faces,
                           texture2d<float> t0, texture2d<float> t1, texture2d<float> t2, texture2d<float> t3, sampler s) {
        float2 euv;
        bool ok = true;
        if (p.kind == 0) {
            euv = local;
        } else {
            float2 xy = float2(local.x * 2.0 - 1.0, 1.0 - local.y * 2.0);
            float3 c = float3(xy.x * p.tanHalf.x, xy.y * p.tanHalf.y, 1.0);
            if (p.kind == 5) {
                // Stereographic view from far above the pole: the plane point (u, v) is the direction (2u, r2 - 1, 2v) / (1 + r2); the centre is straight down.
                float2 q = xy * p.tanHalf * 2.0;
                float r2 = dot(q, q);
                c = float3(2.0 * q.x, r2 - 1.0, 2.0 * q.y) / (1.0 + r2);
            }
            float3 d = float3(dot(p.rot0.xyz, c), dot(p.rot1.xyz, c), dot(p.rot2.xyz, c));
            euv = mapDirection(d, p.kind == 5 ? 1u : p.kind, faces, float2(float(max(p.cubeColumns, 1u)), float(max(p.cubeRows, 1u))), ok);
        }
        if (!ok) return float3(0.0);
        float4 rect = eyeRect(p.layout, eye, p.swapEyes);
        // Stay half a texel inside the eye's own part of the frame so a filter never reaches into the other eye.
        float2 eyePixels = max(p.frameSize * rect.zw, float2(2.0));
        float2 inset = 0.5 / eyePixels;
        euv = clamp(euv, inset, 1.0 - inset);
        float2 fuv = rect.xy + euv * rect.zw;
        if (p.layout == 3) {
            // Two separate views: the right one has its own planes.
            uint e = p.swapEyes != 0 ? 1 - eye : eye;
            if (e == 1) return fetchRGB(t2, t3, s, fuv, p);
        }
        return fetchRGB(t0, t1, s, fuv, p);
    }

    fragment float4 projFragment(VOut in [[stage_in]],
                                 constant Params& p [[buffer(0)]],
                                 constant float4* faces [[buffer(1)]],
                                 texture2d<float> t0 [[texture(0)]],
                                 texture2d<float> t1 [[texture(1)]],
                                 texture2d<float> t2 [[texture(2)]],
                                 texture2d<float> t3 [[texture(3)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float3 rgb;
        if (p.layout == 0) {
            rgb = eyeColor(0, in.uv, p, faces, t0, t1, t2, t3, s);
        } else if (p.view == 4) {
            uint eye = in.uv.x < 0.5 ? 0 : 1;
            float2 local = float2(fract(in.uv.x * 2.0), in.uv.y);
            rgb = eyeColor(eye, local, p, faces, t0, t1, t2, t3, s);
        } else if (p.view == 5) {
            uint eye = in.uv.y < 0.5 ? 0 : 1;
            float2 local = float2(in.uv.x, fract(in.uv.y * 2.0));
            rgb = eyeColor(eye, local, p, faces, t0, t1, t2, t3, s);
        } else if (p.view == 2 || p.view == 3) {
            float3 l = toLinear(eyeColor(0, in.uv, p, faces, t0, t1, t2, t3, s), p.transfer);
            float3 r = toLinear(eyeColor(1, in.uv, p, faces, t0, t1, t2, t3, s), p.transfer);
            float3 o;
            if (p.view == 2) {
                // Dubois least-squares red/cyan.
                o = float3(dot(float3(0.437, 0.449, 0.164), l) + dot(float3(-0.011, -0.032, -0.007), r),
                           dot(float3(-0.062, -0.062, -0.024), l) + dot(float3(0.377, 0.761, 0.009), r),
                           dot(float3(-0.048, -0.050, -0.017), l) + dot(float3(-0.026, -0.093, 1.234), r));
            } else {
                // Dubois least-squares green/magenta (left eye green).
                o = float3(dot(float3(-0.062, -0.158, -0.039), l) + dot(float3(0.529, 0.705, 0.024), r),
                           dot(float3(0.284, 0.668, 0.143), l) + dot(float3(-0.016, -0.015, -0.065), r),
                           dot(float3(-0.015, -0.027, 0.021), l) + dot(float3(0.009, 0.075, 0.937), r));
            }
            rgb = toEncoded(o, p.transfer);
        } else {
            rgb = eyeColor(p.view == 1 ? 1 : 0, in.uv, p, faces, t0, t1, t2, t3, s);
        }
        return float4(clamp(rgb, 0.0, 1.0), 1.0);
    }
    """
}
