#[compute]
#version 460

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 0, rgba16f) uniform restrict readonly image2D reflection;
layout(set = 0, binding = 1, rgba16f) uniform restrict image2D color_image;

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(p, imageSize(color_image)))) return;
    vec3 light = imageLoad(reflection, p).rgb;
    if (!any(greaterThan(light, vec3(0.0))) || any(isnan(light)) || any(isinf(light))) return;
    vec4 base = imageLoad(color_image, p);
    imageStore(color_image, p, vec4(min(base.rgb + light, vec3(65504.0)), base.a));
}
