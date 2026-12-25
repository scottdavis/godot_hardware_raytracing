#[compute]
#version 460
#extension GL_EXT_ray_query : require

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform accelerationStructureEXT scene_tlas;
layout(rgba16f, set = 0, binding = 1) uniform writeonly restrict image2D reflection;
layout(set = 0, binding = 2) uniform sampler2D depth_tex;
layout(set = 0, binding = 3) uniform sampler2D normal_roughness_tex;
layout(set = 0, binding = 4, std140) uniform SunParams {
	vec4 sun;         // xyz = normalized world direction toward sun, w = strength (0 = disabled)
	vec4 settings;    // x = tan(angular_radius), y = max ray distance, z = ray count (1..8), w = frame seed (0 = temporal off)
	vec4 gi;          // strength, maximum length, rays, pixel stride
	mat4 projection;
	vec4 reflections; // x = strength (0..1), y = max ray distance, z = max_roughness, w = fallback instance count (0 = disabled)
} sun_ubo;
layout(rgba16f, set = 0, binding = 5) uniform readonly restrict image2D opaque_color;
layout(set = 0, binding = 6, std430) readonly buffer InstanceRadiance {
	vec4 entries[]; // rgb = linear approximate radiance, w = validity (> 0 when valid)
} instance_radiance;

layout(push_constant, std430) uniform PushConstants {
	mat4 inverse_projection;
	vec4 camera_x;
	vec4 camera_y;
	vec4 camera_z;
	vec4 params; // x = radius, y = strength, z = bias, w = samples
} pc;

const float DIELECTRIC_F0 = 0.04;
const float MAX_RADIANCE = 12.0;

// Godot Forward+ packs roughness into normal_roughness.w using the upper half
// (values > 0.5) as an inverted encoding alongside a 127/255 scale.
float unpack_roughness(float packed) {
	float r = (packed > 0.5) ? (1.0 - packed) : packed;
	return clamp(r / (127.0 / 255.0), 0.0, 1.0);
}

// The TLAS determines the closest surface. Only fetch radiance if that
// surface is also visible to the camera, never from a foreground occluder.
vec3 radiance_at(vec3 hit, vec3 direction, bool is_ortho, ivec2 size, out float edge_fade) {
	edge_fade = 0.0;
	vec4 clip = sun_ubo.projection * vec4(hit, 1.0);
	if (clip.w <= 0.0) {
		return vec3(0.0);
	}
	vec3 ndc = clip.xyz / clip.w;
	if (!(ndc.z > 0.0 && ndc.z <= 1.0)) {
		return vec3(0.0);
	}
	if (sun_ubo.projection[1][1] > 0.0) {
		ndc.y = -ndc.y;
	}
	vec2 uv = ndc.xy * 0.5 + 0.5;
	if (any(isnan(uv)) || any(lessThan(uv, vec2(0.0))) || any(greaterThanEqual(uv, vec2(1.0)))) {
		return vec3(0.0);
	}
	ivec2 p = clamp(ivec2(uv * vec2(size)), ivec2(0), size - 1);
	float depth = texelFetch(depth_tex, p, 0).r;
	if (!(depth > 0.0)) {
		return vec3(0.0);
	}
	vec4 surface = pc.inverse_projection * vec4(0.0, 0.0, depth, 1.0);
	if (abs(surface.w) < 1e-6) {
		return vec3(0.0);
	}
	vec3 n = texelFetch(normal_roughness_tex, p, 0).xyz * 2.0 - 1.0;
	float n_len2 = dot(n, n);
	if (n_len2 < 1e-6) {
		return vec3(0.0);
	}
	n *= inversesqrt(n_len2);
	vec3 eye;
	if (is_ortho) {
		eye = vec3(0.0, 0.0, 1.0);
	} else {
		float hit_len2 = dot(hit, hit);
		if (hit_len2 < 1e-12) {
			return vec3(0.0);
		}
		eye = -hit * inversesqrt(hit_len2);
	}
	float tolerance = max(0.015, abs(hit.z) * 0.004);
	tolerance /= clamp(abs(dot(n, eye)), 0.25, 1.0);
	if (!(abs(surface.z / surface.w - hit.z) <= tolerance)) {
		return vec3(0.0);
	}
	if (!(dot(n, direction) < 0.0)) {
		return vec3(0.0);
	}
	vec3 color = imageLoad(opaque_color, p).rgb;
	if (any(isnan(color)) || any(isinf(color))) {
		return vec3(0.0);
	}
	vec2 edge = smoothstep(vec2(0.0), vec2(0.1), min(uv, 1.0 - uv));
	edge_fade = edge.x * edge.y;
	return clamp(color, vec3(0.0), vec3(MAX_RADIANCE));
}

// Per-TLAS-instance approximate linear radiance (rgb) and validity (w).
// Guarded by sun_ubo.reflections.w (active instance count; 0 disables) and
// the runtime buffer length so stale or resized buffers never read out of bounds.
vec3 instance_fallback_radiance(int instance_id, out float validity) {
	validity = 0.0;
	if (instance_id < 0) {
		return vec3(0.0);
	}
	float count_f = sun_ubo.reflections.w;
	if (isnan(count_f) || isinf(count_f) || count_f <= 0.0) {
		return vec3(0.0);
	}
	int buffer_len = instance_radiance.entries.length();
	if (buffer_len <= 0) {
		return vec3(0.0);
	}
	int active_count = (count_f >= float(buffer_len))
		? buffer_len
		: min(int(floor(count_f + 0.5)), buffer_len);
	if (active_count <= 0 || instance_id >= active_count) {
		return vec3(0.0);
	}
	vec4 entry = instance_radiance.entries[instance_id];
	if (any(isnan(entry)) || any(isinf(entry)) || entry.w <= 0.0) {
		return vec3(0.0);
	}
	validity = clamp(entry.w, 0.0, 1.0);
	return clamp(entry.rgb, vec3(0.0), vec3(MAX_RADIANCE));
}

void main() {
	ivec2 size = textureSize(depth_tex, 0);
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, size)) || any(greaterThanEqual(pixel, imageSize(reflection)))) {
		return;
	}

	imageStore(reflection, pixel, vec4(0.0));

	float strength = clamp(sun_ubo.reflections.x, 0.0, 1.0);
	float max_dist = sun_ubo.reflections.y;
	float max_roughness = clamp(sun_ubo.reflections.z, 0.0, 1.0);
	float bias = max(pc.params.z, 0.0);
	float base_t_min = max(bias * 0.1, 1e-4);
	if (strength <= 0.0 || max_dist <= base_t_min || max_roughness <= 0.0) {
		return;
	}

	float depth = texelFetch(depth_tex, pixel, 0).r;
	if (depth <= 0.0) {
		return;
	}

	vec4 nr = texelFetch(normal_roughness_tex, pixel, 0);
	float roughness = unpack_roughness(nr.w);
	if (roughness >= max_roughness) {
		return;
	}

	vec3 view_normal = nr.xyz * 2.0 - 1.0;
	float normal_len2 = dot(view_normal, view_normal);
	if (normal_len2 < 1e-6) {
		return;
	}
	view_normal *= inversesqrt(normal_len2);

	vec2 uv = (vec2(pixel) + 0.5) / vec2(size);
	float ndc_x = uv.x * 2.0 - 1.0;
	float ndc_y = (pc.inverse_projection[1][1] < 0.0) ? (uv.y * 2.0 - 1.0) : (1.0 - uv.y * 2.0);
	vec4 view_h = pc.inverse_projection * vec4(ndc_x, ndc_y, depth, 1.0);
	if (abs(view_h.w) < 1e-6) {
		return;
	}
	vec3 view_pos = view_h.xyz / view_h.w;

	bool is_ortho = sun_ubo.projection[3][3] != 0.0;
	vec3 view_dir; // surface -> camera in view space
	if (is_ortho) {
		view_dir = vec3(0.0, 0.0, 1.0);
	} else {
		float view_len2 = dot(view_pos, view_pos);
		if (view_len2 < 1e-12) {
			return;
		}
		view_dir = -view_pos * inversesqrt(view_len2);
	}

	float ndotv = dot(view_normal, view_dir);
	if (ndotv <= 1e-4) {
		return;
	}
	ndotv = clamp(ndotv, 0.0, 1.0);

	vec3 view_refl = normalize(reflect(-view_dir, view_normal));

	mat3 cam_basis = mat3(pc.camera_x.xyz, pc.camera_y.xyz, pc.camera_z.xyz);
	vec3 cam_origin = vec3(pc.camera_x.w, pc.camera_y.w, pc.camera_z.w);

	vec3 world_pos = cam_origin + cam_basis * view_pos;
	vec3 world_normal = cam_basis * view_normal;
	float wn_len2 = dot(world_normal, world_normal);
	if (wn_len2 < 1e-6) {
		return;
	}
	world_normal *= inversesqrt(wn_len2);

	vec3 world_refl = cam_basis * view_refl;
	float wr_len2 = dot(world_refl, world_refl);
	if (wr_len2 < 1e-6) {
		return;
	}
	world_refl *= inversesqrt(wr_len2);

	float dist_scale = is_ortho ? 0.0 : abs(view_pos.z) * 0.0005;
	float normal_bias = (max(bias, 1e-4) + dist_scale) * (1.0 + (1.0 - ndotv));
	float t_min = max(normal_bias * 0.1, 1e-4);
	if (max_dist <= t_min) {
		return;
	}

	vec3 ray_origin = world_pos + world_normal * normal_bias;

	rayQueryEXT ray;
	rayQueryInitializeEXT(ray, scene_tlas, gl_RayFlagsOpaqueEXT, 0xFFu, ray_origin, t_min, world_refl, max_dist);
	while (rayQueryProceedEXT(ray)) {}

	if (rayQueryGetIntersectionTypeEXT(ray, true) == gl_RayQueryCommittedIntersectionNoneEXT) {
		return;
	}

	float dist = rayQueryGetIntersectionTEXT(ray, true);
	float dist_fade = 1.0 - smoothstep(0.8, 1.0, clamp(dist / max_dist, 0.0, 1.0));
	if (dist_fade <= 0.0) {
		return;
	}

	vec3 hit = view_pos + view_normal * normal_bias + view_refl * dist;
	float edge_fade;
	vec3 screen_radiance = radiance_at(hit, view_refl, is_ortho, size, edge_fade);

	vec3 radiance = screen_radiance * edge_fade;
	float fallback_weight = 1.0 - edge_fade;
	if (fallback_weight > 0.0) {
		int instance_id = rayQueryGetIntersectionInstanceIdEXT(ray, true);
		float fallback_valid;
		vec3 fallback_radiance = instance_fallback_radiance(instance_id, fallback_valid);
		radiance += fallback_radiance * (fallback_valid * fallback_weight);
	}
	radiance = clamp(radiance, vec3(0.0), vec3(MAX_RADIANCE));
	if (!any(greaterThan(radiance, vec3(0.0)))) {
		return;
	}

	float rough_weight = (1.0 - smoothstep(0.0, max_roughness, roughness)) * (1.0 - roughness);
	float one_minus_ndotv = 1.0 - ndotv;
	float om2 = one_minus_ndotv * one_minus_ndotv;
	float fresnel = DIELECTRIC_F0 + (max(1.0 - roughness, DIELECTRIC_F0) - DIELECTRIC_F0) * (om2 * om2 * one_minus_ndotv);

	vec3 reflected = radiance * (strength * rough_weight * fresnel * dist_fade);
	imageStore(reflection, pixel, vec4(reflected, 0.0));
}
