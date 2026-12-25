#include <metal_stdlib>
using namespace metal;

struct BackdropMetalParams {
    float4 topColor;
    float4 bottomColor;
    float4 glowColor0;
    float4 glowColor1;
    float4 glowColor2;
    float4 glowColor3;
    float4 glowGeo0;
    float4 glowGeo1;
    float4 glowGeo2;
    float4 glowGeo3;
    float4 contentRect;
    float4 radiiAndShadow;
    float4 opacitiesAndGrad;
    float4 gradVecAndFlags;
    uint4 dims;
};

inline float aircap_sd_rounded_box(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + float2(r);
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

inline float aircap_erf_approx(float x) {
    float s = x < 0.0 ? -1.0 : 1.0;
    float a = fabs(x);
    float t = 1.0 / (1.0 + 0.3275911 * a);
    float y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-a * a);
    return s * y;
}

inline float4 aircap_apply_glow(float4 col, float4 gCol, float4 gGeo, float2 uv, float2 size) {
    float maxSide = max(1.0, max(size.x, size.y));
    float d = length((uv - gGeo.xy) * size) / max(1.0, gGeo.z * maxSide);
    float a = gCol.a * clamp(1.0 - d, 0.0, 1.0);
    col.rgb = gCol.rgb * a + col.rgb * (1.0 - a);
    col.a = a + col.a * (1.0 - a);
    return col;
}

inline float4 aircap_source_over_rgb(float4 dst, float3 rgb, float a) {
    dst.rgb = rgb * a + dst.rgb * (1.0 - a);
    dst.a = a + dst.a * (1.0 - a);
    return dst;
}

kernel void aircap_passthrough_half(
    texture2d<half, access::read> inTex [[texture(0)]],
    texture2d<half, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }
    outTex.write(inTex.read(gid), gid);
}

kernel void aircap_backdrop_composite(
    texture2d<half, access::sample> srcTex [[texture(0)]],
    texture2d<half, access::write> outTex [[texture(1)]],
    constant BackdropMetalParams &P [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = P.dims.x;
    uint outH = P.dims.y;
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }

    float2 pos = float2(float(gid.x) + 0.5, float(gid.y) + 0.5);
    float2 size = float2(float(outW), float(outH));

    float outerR = P.radiiAndShadow.y;
    float outerCov = 1.0;
    if (outerR > 0.5) {
        float dOut = aircap_sd_rounded_box(pos - size * 0.5, size * 0.5, outerR);
        outerCov = clamp(0.5 - dOut, 0.0, 1.0);
        if (outerCov <= 0.0) {
            outTex.write(half4(0.0), gid);
            return;
        }
    }

    float2 contentOrigin = P.contentRect.xy;
    float2 contentSize = P.contentRect.zw;
    float2 cCenter = contentOrigin + contentSize * 0.5;
    float innerR = P.radiiAndShadow.x;
    float dContent = aircap_sd_rounded_box(pos - cCenter, contentSize * 0.5, innerR);
    float hw = P.opacitiesAndGrad.w;

    // Interior early-out for verified-opaque foreground pixels (skips gradient, glows, SDF shadow, and borders).
    if (P.gradVecAndFlags.w > 0.5 && outerCov >= 1.0 && dContent < -(hw * 1.5 + 1.0)) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 suv = (pos - contentOrigin) / max(float2(1.0), contentSize);
        float4 fg = float4(srcTex.sample(s, suv));
        fg.a = 1.0;
        if (P.dims.w == 0u) {
            fg.rgb = clamp(fg.rgb, 0.0, 1.0);
        } else {
            fg.rgb = max(fg.rgb, float3(0.0));
        }
        outTex.write(half4(fg), gid);
        return;
    }

    // Linear gradient in CG Y-up centered coordinates
    float2 pc = float2(pos.x - size.x * 0.5, (size.y - pos.y) - size.y * 0.5);
    float t = clamp(0.5 + (pc.x * P.gradVecAndFlags.x + pc.y * P.gradVecAndFlags.y) * P.gradVecAndFlags.z, 0.0, 1.0);
    float4 col = mix(P.topColor, P.bottomColor, t);
    col.rgb *= col.a;

    // Radial glows in CG Y-up normalized UV space
    uint glowCount = min(P.dims.z, 4u);
    if (glowCount > 0u) {
        float2 uv = float2(pos.x / size.x, 1.0 - pos.y / size.y);
        col = aircap_apply_glow(col, P.glowColor0, P.glowGeo0, uv, size);
        if (glowCount > 1u) { col = aircap_apply_glow(col, P.glowColor1, P.glowGeo1, uv, size); }
        if (glowCount > 2u) { col = aircap_apply_glow(col, P.glowColor2, P.glowGeo2, uv, size); }
        if (glowCount > 3u) { col = aircap_apply_glow(col, P.glowColor3, P.glowGeo3, uv, size); }
    }

    // Analytical SDF rounded-box shadow
    float shadowBlur = P.radiiAndShadow.z;
    float shadowOffDown = P.radiiAndShadow.w;
    float shadowAlpha = P.opacitiesAndGrad.x;
    if (shadowAlpha > 0.001 && shadowBlur > 0.5 && dContent > -1.0) {
        float2 sPos = pos - float2(cCenter.x, cCenter.y + shadowOffDown);
        float dShad = aircap_sd_rounded_box(sPos, contentSize * 0.5, innerR);
        float sigma = max(1.0, shadowBlur * 0.5);
        float sh = 0.5 * (1.0 - aircap_erf_approx(dShad / (sigma * 1.41421356)));
        float sa = clamp(shadowAlpha * sh, 0.0, 1.0);
        col.rgb *= (1.0 - sa);
        col.a = sa + col.a * (1.0 - sa);
    }

    // Rounded-rect foreground blit
    float fgCov = clamp(0.5 - dContent, 0.0, 1.0);
    if (fgCov > 0.0) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 suv = (pos - contentOrigin) / max(float2(1.0), contentSize);
        float4 fg = float4(srcTex.sample(s, suv));
        if (P.gradVecAndFlags.w > 0.5) {
            fg.a = 1.0;
        }
        float effA = fg.a * fgCov;
        col.rgb = fg.rgb * fgCov + col.rgb * (1.0 - effA);
        col.a = effA + col.a * (1.0 - effA);
    }

    // Outer dark hairline and inner white border
    float outerHairlineAlpha = P.opacitiesAndGrad.z;
    if (outerHairlineAlpha > 0.0) {
        float cov = clamp(hw * 0.5 + 0.5 - fabs(dContent), 0.0, 1.0);
        float a = outerHairlineAlpha * cov;
        if (a > 0.0) {
            col = aircap_source_over_rgb(col, float3(0.0), a);
        }
    }
    float borderAlpha = P.opacitiesAndGrad.y;
    if (borderAlpha > 0.0) {
        float cov = clamp(hw * 0.5 + 0.5 - fabs(dContent + hw), 0.0, 1.0);
        float a = borderAlpha * cov;
        if (a > 0.0) {
            col = aircap_source_over_rgb(col, float3(1.0), a);
        }
    }

    if (P.dims.w == 0u) {
        col = clamp(col, 0.0, 1.0);
    } else {
        col.rgb = max(col.rgb, float3(0.0));
        col.a = clamp(col.a, 0.0, 1.0);
    }
    col *= outerCov;
    outTex.write(half4(col), gid);
}
