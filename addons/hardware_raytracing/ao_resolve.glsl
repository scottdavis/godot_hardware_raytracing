#[compute]
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D visibility;
layout(set = 0, binding = 1, rgba16f) uniform restrict image2D color_image;
layout(set = 0, binding = 2) uniform sampler2D depth_tex;
layout(set = 0, binding = 3) uniform sampler2D normals;
layout(set = 0, binding = 4) uniform sampler2D prev_history;
layout(set = 0, binding = 5, rgba16f) uniform restrict writeonly image2D next_history;

layout(push_constant, std430) uniform PushConstants {
    mat4 prev_clip_from_current_clip;
    vec4 camera_x;
    vec4 camera_y;
    vec4 camera_z;
    vec4 settings; // x = temporal weight [0..0.95], 0 when disabled/invalid; yzw reserved
} pc;

vec2 oct_sign_not_zero(vec2 v) {
    return vec2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
}

vec2 oct_encode(vec3 n) {
    float l1 = abs(n.x) + abs(n.y) + abs(n.z);
    if (l1 < 1e-6) {
        return vec2(0.0);
    }
    vec2 e = n.xy * (1.0 / l1);
    if (n.z < 0.0) {
        e = (1.0 - abs(e.yx)) * oct_sign_not_zero(e);
    }
    return e;
}

vec3 oct_decode(vec2 e) {
    e = clamp(e, vec2(-1.0), vec2(1.0));
    vec3 n = vec3(e.xy, 1.0 - abs(e.x) - abs(e.y));
    if (n.z < 0.0) {
        n.xy = (1.0 - abs(n.yx)) * oct_sign_not_zero(n.xy);
    }
    float len2 = dot(n, n);
    return len2 > 1e-12 ? n * inversesqrt(len2) : vec3(0.0, 0.0, 1.0);
}

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = imageSize(color_image);
    if (any(greaterThanEqual(p, size))) {
        return;
    }

    float depth = texelFetch(depth_tex, p, 0).r;
    if (depth <= 0.0) {
        imageStore(next_history, p, vec4(1.0, 0.0, 0.0, 0.0));
        return;
    }

    vec3 raw_n = texelFetch(normals, p, 0).xyz;
    vec3 view_n = raw_n * 2.0 - 1.0;
    float view_n_len2 = dot(view_n, view_n);
    vec3 world_n = vec3(0.0, 1.0, 0.0);
    bool valid_normal = false;
    if (view_n_len2 > 1e-6) {
        mat3 cam_basis = mat3(pc.camera_x.xyz, pc.camera_y.xyz, pc.camera_z.xyz);
        vec3 wn = cam_basis * (view_n * inversesqrt(view_n_len2));
        float wn_len2 = dot(wn, wn);
        if (wn_len2 > 1e-6) {
            world_n = wn * inversesqrt(wn_len2);
            valid_normal = true;
        }
    }
    vec2 oct_n = valid_normal ? oct_encode(world_n) : vec2(0.0);

    float sum = 0.0;
    float sum_sq = 0.0;
    float weights = 0.0;
    float nbr_min = 1.0;
    float nbr_max = 0.0;
    float min_dz_x = depth;
    float min_dz_y = depth;
    bool has_dx = false;
    bool has_dy = false;

    // Bilateral filter only visibility. Never blur the underlying color.
    for (int y = -2; y <= 2; ++y) {
        for (int x = -2; x <= 2; ++x) {
            ivec2 q = clamp(p + ivec2(x, y), ivec2(0), size - 1);
            float z = texelFetch(depth_tex, q, 0).r;
            if (z <= 0.0) {
                continue;
            }
            vec3 dn = texelFetch(normals, q, 0).xyz - raw_n;
            float edge_w = exp2(-64.0 * abs(z - depth) / depth - 48.0 * dot(dn, dn));
            float w = exp2(-0.36 * float(x * x + y * y)) * edge_w;
            float v = clamp(texelFetch(visibility, q, 0).r, 0.0, 1.0);
            sum += w * v;
            sum_sq += w * v * v;
            weights += w;
            if (edge_w > 0.25) {
                nbr_min = min(nbr_min, v);
                nbr_max = max(nbr_max, v);
            }
            if (y == 0 && (x == -1 || x == 1) && q.x != p.x) {
                min_dz_x = min(min_dz_x, abs(z - depth));
                has_dx = true;
            }
            if (x == 0 && (y == -1 || y == 1) && q.y != p.y) {
                min_dz_y = min(min_dz_y, abs(z - depth));
                has_dy = true;
            }
        }
    }

    float inv_weights = 1.0 / max(weights, 1e-6);
    float spatial_ao = clamp(sum * inv_weights, 0.0, 1.0);
    float variance = max(sum_sq * inv_weights - spatial_ao * spatial_ao, 0.0);
    float sigma = sqrt(variance);
    nbr_min = min(nbr_min, spatial_ao);
    nbr_max = max(nbr_max, spatial_ao);

    float resolved_ao = spatial_ao;
    float max_weight = (pc.settings.x > 0.0) ? min(pc.settings.x, 0.95) : 0.0;
    if (max_weight > 0.0 && valid_normal) {
        vec2 uv = (vec2(p) + 0.5) / vec2(size);
        vec4 prev_clip = pc.prev_clip_from_current_clip * vec4(uv * 2.0 - 1.0, depth, 1.0);
        if (prev_clip.w > 1e-6) {
            vec3 prev_ndc = prev_clip.xyz / prev_clip.w;
            vec2 prev_uv = prev_ndc.xy * 0.5 + 0.5;
            if (prev_ndc.z > 0.0 && prev_ndc.z <= 1.0
                    && prev_uv.x >= 0.0 && prev_uv.x < 1.0
                    && prev_uv.y >= 0.0 && prev_uv.y < 1.0) {
                ivec2 prev_size = textureSize(prev_history, 0);
                if (prev_size.x > 0 && prev_size.y > 0) {
                    ivec2 prev_p = clamp(ivec2(floor(prev_uv * vec2(prev_size))), ivec2(0), prev_size - 1);
                    vec4 hist = texelFetch(prev_history, prev_p, 0);
                    if (!any(isnan(hist)) && !any(isinf(hist)) && hist.g > 0.0) {
                        float expected_prev_depth = prev_ndc.z;
                        float slope_rel = 0.0;
                        if (has_dx) {
                            slope_rel += min_dz_x / depth;
                        }
                        if (has_dy) {
                            slope_rel += min_dz_y / depth;
                        }
                        slope_rel = min(slope_rel, 0.05);
                        float rel_depth_tol = clamp(0.015 + 1.5 * slope_rel, 0.015, 0.06);
                        float depth_tol = rel_depth_tol * max(expected_prev_depth, 1e-5) + 1e-6;
                        float depth_err = abs(hist.g - expected_prev_depth);
                        float depth_weight = 1.0 - smoothstep(0.5 * depth_tol, depth_tol, depth_err);

                        vec3 prev_world_n = oct_decode(hist.ba);
                        float normal_weight = smoothstep(0.90, 0.97, dot(world_n, prev_world_n));

                        float history_validity = depth_weight * normal_weight;
                        if (history_validity > 0.0) {
                            float prev_vis = clamp(hist.r, 0.0, 1.0);
                            const float clamp_gamma = 1.25;
                            float clamp_min = max(nbr_min, spatial_ao - clamp_gamma * sigma);
                            float clamp_max = min(nbr_max, spatial_ao + clamp_gamma * sigma);
                            float clamped_vis = clamp(prev_vis, clamp_min, clamp_max);
                            float clamp_delta = abs(prev_vis - clamped_vis);
                            float motion_fade = exp(-4.0 * clamp_delta);
                            float blend = max_weight * history_validity * motion_fade;
                            resolved_ao = mix(spatial_ao, clamped_vis, blend);
                        }
                    }
                }
            }
        }
    }

    imageStore(next_history, p, vec4(resolved_ao, depth, oct_n));
    vec4 color = imageLoad(color_image, p);
    imageStore(color_image, p, vec4(color.rgb * resolved_ao, color.a));
}
