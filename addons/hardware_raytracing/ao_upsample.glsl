#[compute]
#version 450
layout(local_size_x = 8, local_size_y = 8) in;
layout(set=0, binding=0) uniform sampler2D filtered;
layout(set=0, binding=1, rgba16f) uniform restrict image2D color_image;
layout(set=0, binding=2) uniform sampler2D depth_tex;
layout(set=0, binding=3) uniform sampler2D normals;
layout(set=0, binding=4) uniform sampler2D indirect;

layout(push_constant, std430) uniform PushConstants {
    mat4 unused;
    vec4 camera_x;
    vec4 camera_y;
    vec4 camera_z;
    vec4 settings; // x = GI strength (already applied to radiance)
} pc;

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(p, imageSize(color_image)))) return;
    float z = texelFetch(depth_tex, p, 0).r;
    if (z <= 0.0) return;
    float distance_z = (pc.camera_y.w - (pc.camera_z.w == 0.0 ? z : 0.0))
        / (pc.camera_x.w - z * pc.camera_z.w);
    vec3 normal = texelFetch(normals, p, 0).rgb;
    vec4 light = vec4(0);
    float total = 0.0;
    float closest = 1e30;
    vec4 fallback = vec4(1,0,0,0);
    ivec2 last = textureSize(filtered, 0) - 1;
    // Each site represents the upper-left pixel of its 2x2 cell.
    for (int i = 0; i < 4; ++i) {
        ivec2 q = min(p / 2 + ivec2(i & 1, i >> 1), last);
        vec4 sample_data = texelFetch(filtered, q, 0);
        if (sample_data.g <= 0.0) continue;
        vec3 dn = normal - texelFetch(normals, q * 2, 0).rgb;
        // Bilinear support. Even coordinates lie exactly on a sample site.
        vec2 delta = abs(vec2(p - q * 2));
        float spatial = (1.0 - 0.5 * delta.x) * (1.0 - 0.5 * delta.y);
        float w = spatial * exp2(-48.0 * dot(dn,dn)
            - 96.0 * abs(sample_data.g - distance_z) / distance_z);
        vec4 lighting = vec4(sample_data.r, vec3(0));
        if (pc.settings.x > 0.0) lighting.gba = texelFetch(indirect, q, 0).rgb;
        float error = abs(sample_data.g - distance_z);
        if (error < closest) {
            closest = error;
            fallback = lighting;
        }
        light += w * lighting;
        total += w;
    }
    // Thin surfaces can miss every bilateral tap. Prefer the nearest
    // valid depth over a flickering transition to unshaded pixels.
    light = total < 0.001 ? fallback : light / total;
    vec4 c = imageLoad(color_image, p);
    imageStore(color_image, p, vec4(c.rgb * light.r + 0.22 * light.gba, c.a));
}
