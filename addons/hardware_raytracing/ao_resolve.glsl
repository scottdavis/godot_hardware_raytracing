#[compute]
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D visibility; // .r visibility, .gba indirect linear RGB (strength-scaled)
layout(set = 0, binding = 1, rgba16f) uniform restrict image2D color_image;
layout(set = 0, binding = 2) uniform sampler2D depth_tex;
layout(set = 0, binding = 3) uniform sampler2D normals;
layout(set = 0, binding = 4) uniform sampler2D prev_history;
layout(set = 0, binding = 5, rgba16f) uniform restrict writeonly image2D next_history;
layout(set = 0, binding = 6) uniform sampler2D prev_gi;
layout(set = 0, binding = 7, rgba16f) uniform restrict writeonly image2D next_gi;

layout(set=0, binding=8, std140) uniform Lighting {
    vec4 sun;
    vec4 settings;
    vec4 gi;
    mat4 projection;
} lighting;

layout(push_constant, std430) uniform PushConstants {
    mat4 prev_clip_from_current_clip;
    vec4 camera_x;
    vec4 camera_y;
    vec4 camera_z;
    vec4 settings; // x = temporal weight [0..0.95], 0 when disabled/invalid; yzw previous projection depth coefficients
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

// Positive view distance from projection (z.z, w.z, z.w).
float view_depth(float z, vec3 coeff) {
    float ww = coeff.z == 0.0 ? 1.0 : 0.0;
    return (coeff.y - z * ww) / (coeff.x - z * coeff.z);
}

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    ivec2 full_size = imageSize(color_image);
    ivec2 size = textureSize(visibility, 0);
    int stride = size == full_size ? 1 : 2;
    if (any(greaterThanEqual(p, size))) {
        return;
    }

    float depth = texelFetch(depth_tex, p * stride, 0).r;
    if (depth <= 0.0) {
        imageStore(next_history, p, vec4(1.0, 0.0, 0.0, 0.0));
        imageStore(next_gi, p, vec4(0.0));
        return;
    }

    vec3 coeff = vec3(pc.camera_x.w, pc.camera_y.w, pc.camera_z.w);
    float distance_z = view_depth(depth, coeff);
    vec3 raw_n = texelFetch(normals, p * stride, 0).xyz;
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
    vec3 gi_sum = vec3(0.0);
    vec3 gi_sum_sq = vec3(0.0);
    vec3 gi_nbr_min = vec3(65504.0);
    vec3 gi_nbr_max = vec3(0.0);
    float min_dz_x = distance_z;
    float min_dz_y = distance_z;
    bool has_dx = false;
    bool has_dy = false;

    // Bilateral filter only visibility and indirect GI. Never blur the underlying color.
    // Sparse emissive hits need a broader footprint than contact shadows.
    int visibility_radius = stride == 2 ? 1 : 2;
    int radius = lighting.gi.x > 0.0 ? 3 : visibility_radius;
    float gi_weights = 0.0;
    for (int y = -radius; y <= radius; ++y) {
        for (int x = -radius; x <= radius; ++x) {
            ivec2 q = clamp(p + ivec2(x, y), ivec2(0), size - 1);
            float z = texelFetch(depth_tex, q * stride, 0).r;
            if (z <= 0.0) {
                continue;
            }
            vec3 dn = texelFetch(normals, q * stride, 0).xyz - raw_n;
            float dz = abs(view_depth(z, coeff) - distance_z);
            float edge_w = exp2(-64.0 * dz / distance_z - 48.0 * dot(dn, dn));
            float w = exp2(-0.36 * float(x * x + y * y)) * edge_w;
            vec4 raw = texelFetch(visibility, q, 0);
            float v = clamp(raw.r, 0.0, 1.0);
            if (lighting.gi.x > 0.0) {
                vec3 g = (any(isnan(raw.gba)) || any(isinf(raw.gba)))
                    ? vec3(0.0)
                    : clamp(raw.gba, vec3(0.0), vec3(65504.0));
                float gi_edge = exp2(-60.0 * dz / distance_z - 12.0 * dot(dn, dn));
                float gi_w = gi_edge * exp2(-0.105 * float(x*x + y*y));
                gi_sum += gi_w * g;
                gi_sum_sq += gi_w * g * g;
                gi_weights += gi_w;
                if (gi_edge > 0.25) {
                    gi_nbr_min = min(gi_nbr_min, g);
                    gi_nbr_max = max(gi_nbr_max, g);
                }
                if (abs(x) > visibility_radius || abs(y) > visibility_radius) continue;
            }
            sum += w * v;
            sum_sq += w * v * v;
            weights += w;
            if (edge_w > 0.25) {
                nbr_min = min(nbr_min, v);
                nbr_max = max(nbr_max, v);
            }
            if (y == 0 && (x == -1 || x == 1) && q.x != p.x) {
                min_dz_x = min(min_dz_x, dz);
                has_dx = true;
            }
            if (x == 0 && (y == -1 || y == 1) && q.y != p.y) {
                min_dz_y = min(min_dz_y, dz);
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

    float inv_gi = 1.0 / max(1e-6, gi_weights);
    vec3 spatial_gi = clamp(gi_sum * inv_gi, vec3(0.0), vec3(65504.0));
    vec3 gi_variance = max(gi_sum_sq * inv_gi - spatial_gi * spatial_gi, vec3(0.0));
    vec3 gi_sigma = sqrt(gi_variance);
    gi_nbr_min = min(gi_nbr_min, spatial_gi);
    gi_nbr_max = max(gi_nbr_max, spatial_gi);

    float resolved_ao = spatial_ao;
    vec3 resolved_gi = spatial_gi;
    float max_weight = (pc.settings.x > 0.0) ? min(pc.settings.x, 0.95) : 0.0;
    if (max_weight > 0.0 && valid_normal) {
        vec2 uv = (vec2(p * stride) + 0.5) / vec2(full_size);
        vec4 prev_clip = pc.prev_clip_from_current_clip * vec4(uv * 2.0 - 1.0, depth, 1.0);
        if (prev_clip.w > 1e-6) {
            vec3 prev_ndc = prev_clip.xyz / prev_clip.w;
            vec2 prev_uv = prev_ndc.xy * 0.5 + 0.5;
            if (prev_ndc.z > 0.0 && prev_ndc.z <= 1.0
                    && prev_uv.x >= 0.0 && prev_uv.x < 1.0
                    && prev_uv.y >= 0.0 && prev_uv.y < 1.0) {
                float expected = view_depth(prev_ndc.z, pc.settings.yzw);
                float slope = (has_dx ? min_dz_x : 0.0) + (has_dy ? min_dz_y : 0.0);
                float tolerance = max(0.002, expected * clamp(0.015 + 1.5 * slope / distance_z, 0.015, 0.06));

                // Reject each bilinear tap independently before combining history.
                vec2 position = (prev_uv * vec2(full_size) - 0.5) / float(stride);
                ivec2 base = ivec2(floor(position));
                vec2 f = fract(position);
                float total = 0.0;
                float history = 0.0;
                float gi_total = 0.0;
                vec3 gi_history = vec3(0.0);
                for (int i = 0; i < 4; ++i) {
                    ivec2 offset = ivec2(i & 1, i >> 1);
                    ivec2 q = base + offset;
                    if (any(lessThan(q, ivec2(0))) || any(greaterThanEqual(q, size))) continue;
                    vec4 hist = texelFetch(prev_history, q, 0);
                    if (hist.g <= 0.0 || any(isnan(hist)) || any(isinf(hist))) continue;
                    vec2 factors = mix(1.0 - f, f, vec2(offset));
                    float w = factors.x * factors.y;
                    w *= 1.0 - smoothstep(0.5 * tolerance, tolerance, abs(hist.g - expected));
                    w *= smoothstep(0.90, 0.97, dot(world_n, oct_decode(hist.ba)));
                    history += hist.r * w;
                    total += w;
                    if (w > 0.0) {
                        vec3 prev_g = texelFetch(prev_gi, q, 0).rgb;
                        if (!any(isnan(prev_g)) && !any(isinf(prev_g))) {
                            gi_history += clamp(prev_g, vec3(0.0), vec3(65504.0)) * w;
                            gi_total += w;
                        }
                    }
                }
                if (total > 1e-5) {
                    float prev_vis = history / total;
                    float lo = max(nbr_min, spatial_ao - 1.25 * sigma);
                    float hi = min(nbr_max, spatial_ao + 1.25 * sigma);
                    float safe_vis = clamp(prev_vis, lo, hi);
                    float blend = max_weight * total * exp(-4.0 * abs(prev_vis - safe_vis));
                    resolved_ao = mix(spatial_ao, safe_vis, blend);
                }
                if (gi_total > 1e-5) {
                    vec3 prev_gi_rgb = gi_history / gi_total;
                    vec3 gi_lo = max(gi_nbr_min, spatial_gi - 1.5 * gi_sigma);
                    vec3 gi_hi = min(gi_nbr_max, spatial_gi + 1.5 * gi_sigma);
                    vec3 safe_gi = clamp(prev_gi_rgb, gi_lo, gi_hi);
                    float gi_excess = length(prev_gi_rgb - safe_gi) / max(length(spatial_gi), 0.1);
                    float gi_blend = clamp(max_weight * gi_total * exp(-4.0 * gi_excess), 0.0, 0.95);
                    resolved_gi = mix(spatial_gi, safe_gi, gi_blend);
                }
            }
        }
    }

    imageStore(next_history, p, vec4(resolved_ao, distance_z, oct_n));
    imageStore(next_gi, p, vec4(resolved_gi, 0.0));
    if (stride == 2) return; // Reconstruct lighting before composition.
    vec4 color = imageLoad(color_image, p);
    // No albedo buffer. Use the same diffuse reflectance in light and shade.
    imageStore(color_image, p, vec4(color.rgb * resolved_ao + 0.22 * resolved_gi, color.a));
}
