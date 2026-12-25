#[compute]
#version 450
layout(local_size_x = 8, local_size_y = 8) in;
layout(set=0,binding=0) uniform sampler2D visibility;
layout(set=0,binding=1,rgba16f) uniform restrict image2D color_image;
layout(set=0,binding=2) uniform sampler2D depth_tex;
layout(set=0,binding=3) uniform sampler2D normals;

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = imageSize(color_image);
    if (any(greaterThanEqual(p, size))) return;
    float depth = texelFetch(depth_tex, p, 0).r;
    if (depth <= 0.0) return;
    vec3 n = texelFetch(normals, p, 0).xyz;
    float sum = 0.0;
    float weights = 0.0;
    // Bilateral filter only visibility. Never blur the underlying color.
    for (int y = -2; y <= 2; ++y) {
        for (int x = -2; x <= 2; ++x) {
            ivec2 q = clamp(p + ivec2(x,y), ivec2(0), size - 1);
            float z = texelFetch(depth_tex, q, 0).r;
            vec3 dn = texelFetch(normals, q, 0).xyz - n;
            float w = exp2(-0.36 * float(x*x + y*y) - 64.0 * abs(z-depth)/depth - 48.0 * dot(dn,dn));
            sum += w * texelFetch(visibility, q, 0).r;
            weights += w;
        }
    }
    vec4 color = imageLoad(color_image, p);
    imageStore(color_image, p, vec4(color.rgb * (sum / weights), color.a));
}
