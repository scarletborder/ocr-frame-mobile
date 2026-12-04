#include <metal_stdlib>
using namespace metal;

struct EnhanceParams {
    float mode;
    float strength;
    float saturation;
    float contrast;
    float brightness;
    float whitePoint;
    float detail;
    float inkProtection;
    float whiteBalance;
    float colorProtection;
    float highDetail;
};

constant float3 kLuma = float3(0.2126, 0.7152, 0.0722);

static inline float document_saturation(float3 color) {
    float hi = max(max(color.r, color.g), color.b);
    float lo = min(min(color.r, color.g), color.b);
    return (hi - lo) / max(hi, 0.001);
}

kernel void document_enhance(
    texture2d<float, access::read> source [[texture(0)]],
    texture2d<float, access::sample> background [[texture(1)]],
    texture2d<float, access::write> destination [[texture(2)]],
    constant EnhanceParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    const uint width = destination.get_width();
    const uint height = destination.get_height();
    if (gid.x >= width || gid.y >= height) {
        return;
    }

    constexpr sampler linearSampler(coord::normalized,
                                    address::clamp_to_edge,
                                    filter::linear);
    float2 uv = (float2(float(gid.x), float(gid.y)) + 0.5)
        / float2(float(width), float(height));

    float3 rgb = source.read(gid).rgb;
    float3 bg = background.sample(linearSampler, uv).rgb;
    float bgLuma = max(dot(bg, kLuma), 0.04);
    float luma = dot(rgb, kLuma);
    float3 color = rgb;

    if (params.mode < 0.5) {
        // 现代文档：去字迹背景做光照除法。深色字迹与高饱和彩色区域降低增益，
        // 避免把红章/图表一起漂白；增益只抬亮度，不放大色度差。
        float ink = clamp((bgLuma - luma) / max(bgLuma, 0.08), 0.0, 1.0);
        float colorful = smoothstep(0.25, 0.6, document_saturation(rgb));
        float protect = clamp(max(ink * params.inkProtection,
                                  colorful * params.colorProtection), 0.0, 1.0);

        float gain = clamp(params.whitePoint / bgLuma, 0.85, 2.2);
        float gainAmount = mix(1.0, gain, params.strength);
        gainAmount = mix(gainAmount, 1.0, protect);

        // 背景色偏归一化先做：把纸张拉回中性，再只抬亮度。
        // 彩色/字迹像素保持原色度，红章与图表不会被一起漂白。
        float3 paper = bg / max(bgLuma, 0.05);
        float3 paperGain = clamp(1.0 / max(paper, float3(0.2)),
                                 float3(0.75), float3(1.35));
        float3 balance = mix(float3(1.0), paperGain,
                             params.whiteBalance * (1.0 - protect));
        color = rgb * balance;

        float balancedLuma = dot(color, kLuma);
        float lifted = clamp(balancedLuma * gainAmount, 0.0, 1.0);
        color += lifted - balancedLuma;

        float adjustedLuma = dot(color, kLuma);
        color = mix(float3(adjustedLuma), color, params.saturation);
    } else {
        // 重度模糊：小半径拉普拉斯补高频细节，低频背景差补局部对比；
        // 两者都只加在亮度上，避免锐化产生彩边。
        uint2 maxCoord = uint2(width - 1, height - 1);
        float left = dot(source.read(uint2(max(gid.x, 1u) - 1u, gid.y)).rgb, kLuma);
        float right = dot(source.read(uint2(min(gid.x + 1u, maxCoord.x), gid.y)).rgb, kLuma);
        float up = dot(source.read(uint2(gid.x, max(gid.y, 1u) - 1u)).rgb, kLuma);
        float down = dot(source.read(uint2(gid.x, min(gid.y + 1u, maxCoord.y))).rgb, kLuma);
        float laplacian = luma * 4.0 - (left + right + up + down);
        // 死区抑制 JPEG/传感器噪点，只放大真实笔画边缘。
        float highFrequency = sign(laplacian) * max(abs(laplacian) - 0.015, 0.0);
        float lowFrequency = clamp(luma - bgLuma, -0.3, 0.3);
        color = rgb + highFrequency * params.highDetail
                    + lowFrequency * params.detail;

        float adjustedLuma = dot(color, kLuma);
        color = mix(float3(adjustedLuma), color, params.saturation);
    }

    color = (color - 0.5) * params.contrast + 0.5 + params.brightness;
    destination.write(float4(clamp(color, float3(0.0), float3(1.0)), 1.0), gid);
}
