#[compute]
#version 460
#extension GL_EXT_ray_query : require

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform accelerationStructureEXT scene_tlas;
layout(rgba16f, set = 0, binding = 1) uniform restrict image2D visibility;
layout(set = 0, binding = 2) uniform sampler2D depth_tex;
layout(set = 0, binding = 3) uniform sampler2D normal_roughness_tex;
layout(set = 0, binding = 4, std140) uniform SunParams {
	vec4 sun;          // xyz = normalized world direction toward sun, w = strength (0 = disabled)
	vec4 settings;     // x = tan(angular_radius), y = max ray distance, z = ray count (1..8), w = frame seed (0 = temporal off)
	vec4 gi;           // strength, maximum length, rays, pixel stride
	mat4 projection;
	vec4 reflections;  // reflection settings (shared UBO layout)
	vec4 transparency; // x = active transmissive instance count (0 = opaque fast path), y = max hits (1..4), zw = reserved
	vec4 reflection_lighting[12]; // shared buffer, see ao_effect.gd
	vec4 contact; // x = short rays, y = include visible vegetation depth
} sun_ubo;
layout(rgba16f, set = 0, binding = 5) uniform readonly restrict image2D opaque_color;
layout(set = 0, binding = 6, std430) readonly buffer InstanceTransmission {
	vec4 entries[]; // rgb = linear per-channel transmission [0..1], w > 0.5 when transmissive
} instance_transmission;

layout(push_constant, std430) uniform PushConstants {
	mat4 inverse_projection;
	vec4 camera_x;
	vec4 camera_y;
	vec4 camera_z;
	vec4 params; // x = radius, y = strength, z = bias, w = samples
} pc;

const float TWO_PI = 6.28318530717958647692;
const float GOLDEN_RATIO_CONJUGATE = 0.61803398874989484820;
const vec2 R2_ALPHA = vec2(0.75487766624669276005, 0.56984029099805326591);
const vec2 R2_ALPHA_HI = vec2(0.9947302366133866, 0.5164579820065438); // fract(1024.0 * R2_ALPHA)
const int MAX_TRANSMISSIVE_HITS = 4;
const int MAX_CANDIDATE_STEPS = 16;
const vec3 LUMA_WEIGHTS = vec3(0.2126, 0.7152, 0.0722);

bool instance_transmission_of(int instance_id, out vec3 trans_rgb) {
	trans_rgb = vec3(0.0);
	if (instance_id < 0) {
		return false;
	}
	float count_f = sun_ubo.transparency.x;
	if (isnan(count_f) || isinf(count_f) || count_f <= 0.0) {
		return false;
	}
	int buffer_len = instance_transmission.entries.length();
	if (buffer_len <= 0) {
		return false;
	}
	int active_count = (count_f >= float(buffer_len))
		? buffer_len
		: min(int(floor(count_f + 0.5)), buffer_len);
	if (active_count <= 0 || instance_id >= active_count) {
		return false;
	}
	vec4 entry = instance_transmission.entries[instance_id];
	if (any(isnan(entry)) || any(isinf(entry)) || entry.w <= 0.5) {
		return false;
	}
	trans_rgb = clamp(entry.rgb, vec3(0.0), vec3(1.0));
	return true;
}

// Returns scalar ray visibility in [0, 1]. Uses the opaque fast path when the
// scene has no transmissive instances; otherwise attenuates through up to
// max_hits distinct transmissive surfaces while letting any opaque hit fully block.
float trace_visibility_ray(vec3 origin, float t_min, vec3 dir, float t_max, bool has_transmissive, int max_hits) {
	if (!has_transmissive) {
		rayQueryEXT ray;
		rayQueryInitializeEXT(ray, scene_tlas, gl_RayFlagsTerminateOnFirstHitEXT | gl_RayFlagsOpaqueEXT, 0x03u, origin, t_min, dir, t_max);
		while (rayQueryProceedEXT(ray)) {}
		return (rayQueryGetIntersectionTypeEXT(ray, true) == gl_RayQueryCommittedIntersectionNoneEXT) ? 1.0 : 0.0;
	}
	rayQueryEXT ray;
	rayQueryInitializeEXT(ray, scene_tlas, gl_RayFlagsTerminateOnFirstHitEXT, 0x03u, origin, t_min, dir, t_max);
	int seen_ids[MAX_TRANSMISSIVE_HITS];
	int hit_count = 0;
	int steps = 0;
	vec3 throughput = vec3(1.0);
	while (rayQueryProceedEXT(ray)) {
		if (rayQueryGetIntersectionTypeEXT(ray, false) != gl_RayQueryCandidateIntersectionTriangleEXT) {
			continue;
		}
		int inst_id = rayQueryGetIntersectionInstanceIdEXT(ray, false);
		vec3 trans_rgb;
		if (!instance_transmission_of(inst_id, trans_rgb)) {
			rayQueryConfirmIntersectionEXT(ray);
			continue;
		}
		bool already_seen = false;
		for (int k = 0; k < hit_count; ++k) {
			if (seen_ids[k] == inst_id) {
				already_seen = true;
				break;
			}
		}
		if (!already_seen) {
			if (hit_count < max_hits) {
				seen_ids[hit_count] = inst_id;
				hit_count++;
				throughput *= trans_rgb;
				if (max(throughput.r, max(throughput.g, throughput.b)) < 0.01) {
					rayQueryConfirmIntersectionEXT(ray);
					break;
				}
			} else {
				rayQueryConfirmIntersectionEXT(ray);
				break;
			}
		}
		steps++;
		if (steps >= MAX_CANDIDATE_STEPS) {
			rayQueryTerminateEXT(ray);
			break;
		}
	}
	if (rayQueryGetIntersectionTypeEXT(ray, true) != gl_RayQueryCommittedIntersectionNoneEXT) {
		return 0.0;
	}
	return clamp(dot(throughput, LUMA_WEIGHTS), 0.0, 1.0);
}

uvec2 pcg2d(uvec2 v) {
	v = v * 1664525u + 1013904223u;
	v.x += v.y * 1664525u;
	v.y += v.x * 1664525u;
	v = v ^ (v >> 16u);
	v.x += v.y * 1664525u;
	v.y += v.x * 1664525u;
	v = v ^ (v >> 16u);
	return v;
}

vec2 jitter_2d(uvec2 pixel, uint seed, uint stream) {
	uvec2 salt = (stream == 0u) ? uvec2(0u) : uvec2(0x9E3779B9u, 0x85EBCA6Bu);
	vec2 base = vec2(pcg2d(pixel ^ salt) >> 8u) * (1.0 / 16777216.0);
	if (seed == 0u) {
		return base;
	}
	uint lo = seed & 1023u;
	uint hi = ((seed >> 10u) ^ (seed >> 20u)) & 1023u;
	vec2 temporal = fract(float(lo) * R2_ALPHA + float(hi) * R2_ALPHA_HI);
	return fract(base + temporal);
}

void build_onb(vec3 n, out vec3 t, out vec3 b) {
	float s = (n.z >= 0.0) ? 1.0 : -1.0;
	float a = -1.0 / (s + n.z);
	float c = n.x * n.y * a;
	t = vec3(1.0 + s * n.x * n.x * a, s * c, -s * n.x);
	b = vec3(c, s + n.y * n.y * a, -n.y);
}

// The TLAS determines the closest surface. Only fetch radiance if that
// surface is also visible to the camera, never from a foreground occluder.
vec3 radiance_at(vec3 hit, vec3 direction, ivec2 size) {
	vec4 clip = sun_ubo.projection * vec4(hit, 1.0);
	if (clip.w <= 0.0) return vec3(0.0);
	vec3 ndc = clip.xyz / clip.w;
	if (sun_ubo.projection[1][1] > 0.0) ndc.y = -ndc.y;
	vec2 uv = ndc.xy * 0.5 + 0.5;
	if (any(lessThan(uv, vec2(0))) || any(greaterThanEqual(uv, vec2(1)))) return vec3(0);
	ivec2 p = ivec2(uv * vec2(size));
	float depth = texelFetch(depth_tex, p, 0).r;
	if (depth <= 0.0) return vec3(0);
	vec4 surface = pc.inverse_projection * vec4(0,0,depth,1);
	float tolerance = max(0.015, abs(hit.z) * 0.004);
	vec3 n = texelFetch(normal_roughness_tex, p, 0).xyz * 2.0 - 1.0;
	vec3 eye = sun_ubo.projection[3][3] == 0.0 ? normalize(-hit) : vec3(0,0,1);
	tolerance /= clamp(abs(dot(n, eye)), 0.25, 1.0);
	if (abs(surface.z / surface.w - hit.z) > tolerance) return vec3(0);
	if (dot(n, direction) >= 0.0) return vec3(0);
	return clamp(imageLoad(opaque_color, p).rgb, vec3(0), vec3(12));
}

// Alpha-clipped grass and GPU instances leave their actual silhouettes in depth.
// Walk toward the sun in view space. Limit thickness so foreground trunks do
// not project shadows through empty space onto unrelated distant surfaces.
float depth_contact(vec3 start, vec3 dir, float reach, ivec2 size, float jitter) {
	const int steps = 16;
	float thickness = clamp(reach * 0.08, 0.025, 0.12);
	float epsilon = max(0.003, abs(start.z) * 0.0004);
	for (int i = 0; i < steps; ++i) {
		float u = (float(i) + 0.5 + 0.5 * jitter) / float(steps);
		vec3 pos = start + dir * (reach * u);
		vec4 clip = sun_ubo.projection * vec4(pos, 1.0);
		if (clip.w <= 0.0 || clip.z < 0.0 || clip.z > clip.w) break;
		vec2 ndc = clip.xy / clip.w;
		if (sun_ubo.projection[1][1] > 0.0) ndc.y = -ndc.y;
		vec2 uv = ndc * 0.5 + 0.5;
		float edge = 1.0 - max(abs(ndc.x), abs(ndc.y));
		if (edge <= 0.0) break;
		float depth = texelFetch(depth_tex, ivec2(uv * vec2(size)), 0).r;
		if (depth <= 0.0) continue;
		vec4 hit = pc.inverse_projection * vec4(0, 0, depth, 1);
		float gap = hit.z / hit.w - pos.z;
		if (gap > epsilon && gap < thickness)
			return smoothstep(0.0, 0.04, edge) * (1.0 - smoothstep(0.65, 1.0, u));
	}
	return 0.0;
}

void main() {
	ivec2 size = textureSize(depth_tex, 0);
	ivec2 site = ivec2(gl_GlobalInvocationID.xy);
	ivec2 pixel = site * int(sun_ubo.gi.w);
	if (any(greaterThanEqual(pixel, size))) {
		return;
	}

	imageStore(visibility, site, vec4(1.0, 0.0, 0.0, 0.0));
	float depth = texelFetch(depth_tex, pixel, 0).r;
	if (depth <= 0.0) {
		return;
	}

	float radius = pc.params.x;
	float strength = pc.params.y;
	float bias = pc.params.z;
	int sample_count = clamp(int(round(pc.params.w)), 0, 256);

	float sun_strength = sun_ubo.sun.w;
	float sun_tan_radius = max(sun_ubo.settings.x, 0.0);
	float sun_max_dist = sun_ubo.settings.y;
	int sun_sample_count = clamp(int(round(sun_ubo.settings.z)), 0, 8);
	float sun_dir_len2 = dot(sun_ubo.sun.xyz, sun_ubo.sun.xyz);

	float t_min = max(bias * 0.1, 1e-4);
	bool do_ao = (radius > t_min && strength > 0.0 && sample_count > 0);
	bool do_sun = (sun_strength > 0.0 && sun_max_dist > t_min && sun_sample_count > 0 && sun_dir_len2 > 1e-6);
	bool do_gi = sun_ubo.gi.x > 0.0 && sun_ubo.gi.y > t_min;
	if (!do_ao && !do_sun && !do_gi) {
		return;
	}

	vec3 view_normal = texelFetch(normal_roughness_tex, pixel, 0).xyz * 2.0 - 1.0;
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

	mat3 cam_basis = mat3(pc.camera_x.xyz, pc.camera_y.xyz, pc.camera_z.xyz);
	vec3 cam_origin = vec3(pc.camera_x.w, pc.camera_y.w, pc.camera_z.w);

	vec3 world_pos = cam_origin + cam_basis * view_pos;
	vec3 world_normal = normalize(cam_basis * view_normal);

	uint frame_seed = uint(max(round(sun_ubo.settings.w), 0.0));
	bool has_transmissive = sun_ubo.transparency.x > 0.5;
	int max_trans_hits = clamp(int(round(sun_ubo.transparency.y)), 1, MAX_TRANSMISSIVE_HITS);

	float ao = 1.0;
	if (do_ao) {
		vec3 ray_origin = world_pos + world_normal * max(bias, 0.0);

		vec3 tangent;
		vec3 bitangent;
		build_onb(world_normal, tangent, bitangent);

		vec2 jitter = jitter_2d(uvec2(pixel), frame_seed, 0u);
		float occluded = 0.0;
		float inv_samples = 1.0 / float(sample_count);

		for (int i = 0; i < sample_count; ++i) {
			float u1 = clamp((float(i) + jitter.x) * inv_samples, 0.0, 0.999999);
			float u2 = fract(jitter.y + float(i) * GOLDEN_RATIO_CONJUGATE);

			float r = sqrt(u1);
			float phi = TWO_PI * u2;
			vec3 local_dir = vec3(r * cos(phi), r * sin(phi), sqrt(max(0.0, 1.0 - u1)));
			vec3 ray_dir = normalize(tangent * local_dir.x + bitangent * local_dir.y + world_normal * local_dir.z);

			float vis = trace_visibility_ray(ray_origin, t_min, ray_dir, radius, has_transmissive, max_trans_hits);
			occluded += 1.0 - vis;
		}

		ao = clamp(1.0 - (occluded * inv_samples) * strength, 0.0, 1.0);
	}

	float sun_vis = 1.0;
	if (do_sun) {
		vec3 sun_dir = sun_ubo.sun.xyz * inversesqrt(sun_dir_len2);
		float ndotl = dot(world_normal, sun_dir);
		if (ndotl > 1e-4) {
			float grazing = smoothstep(0.0, max(0.2, sun_tan_radius), ndotl);
			bool contact = sun_ubo.contact.x > 0.5;
			float sun_base_bias = contact ? min(bias, 0.004) + abs(view_pos.z) * 0.00015
				: max(bias, 0.004) + length(view_pos) * 0.0005;
			float sun_normal_bias = sun_base_bias * (1.0 + (1.0 - clamp(ndotl, 0.0, 1.0)));
			float sun_t_min = max(sun_normal_bias * 0.1, 1e-4);

			if (sun_max_dist > sun_t_min) {
				vec3 sun_origin = world_pos + world_normal * sun_normal_bias;

				vec3 sun_t;
				vec3 sun_b;
				build_onb(sun_dir, sun_t, sun_b);

				int effective_sun_samples = (sun_tan_radius > 0.0) ? sun_sample_count : 1;
				float inv_sun_samples = 1.0 / float(effective_sun_samples);
				vec2 sun_jitter = jitter_2d(uvec2(pixel), frame_seed, 1u);

				float sun_occluded = 0.0;
				for (int i = 0; i < effective_sun_samples; ++i) {
					vec3 ray_dir = sun_dir;
					if (sun_tan_radius > 0.0) {
						float u1 = clamp((float(i) + sun_jitter.x) * inv_sun_samples, 0.0, 0.999999);
						float u2 = fract(sun_jitter.y + float(i) * GOLDEN_RATIO_CONJUGATE);

						float disk_r = sqrt(u1) * sun_tan_radius;
						float disk_phi = TWO_PI * u2;
						vec2 disk = vec2(cos(disk_phi), sin(disk_phi)) * disk_r;
						ray_dir = normalize(sun_dir + sun_t * disk.x + sun_b * disk.y);

						float ray_ndot = dot(ray_dir, world_normal);
						if (ray_ndot <= 1e-3) {
							ray_dir = normalize(ray_dir + world_normal * (1e-3 - ray_ndot));
						}
					}

					// Taper the last quarter of the contact range across samples.
					float reach = contact ? sun_max_dist * (0.75 + 0.25 * fract(sun_jitter.y + float(i) * 0.618034)) : sun_max_dist;
					float vis = trace_visibility_ray(sun_origin, sun_t_min, ray_dir, max(reach, sun_t_min), has_transmissive, max_trans_hits);
					sun_occluded += 1.0 - vis;
				}

				// Combine by maximum to avoid counting the same blocker twice.
				if (contact && sun_ubo.contact.y > 0.5 && sun_occluded < float(effective_sun_samples) && abs(view_pos.z) < 24.0) {
					float cover = depth_contact(view_pos + view_normal * sun_normal_bias,
						transpose(cam_basis) * sun_dir, sun_max_dist, size, sun_jitter.x);
					cover *= 1.0 - smoothstep(16.0, 24.0, abs(view_pos.z));
					sun_occluded = max(sun_occluded, cover * float(effective_sun_samples));
				}
				sun_vis = clamp(1.0 - (sun_occluded * inv_sun_samples) * sun_strength * grazing, 0.0, 1.0);
			}
		}
	}

	vec3 indirect = vec3(0);
	if (do_gi) {
		vec3 t, b;
		build_onb(world_normal, t, b);
		vec2 jitter = jitter_2d(uvec2(pixel) ^ uvec2(1237, 6971), frame_seed, 0u);
		int count = clamp(int(sun_ubo.gi.z), 1, 16);
		vec3 offset = world_normal * bias;
		for (int i = 0; i < count; ++i) {
			float u = (float(i) + jitter.x) / float(count);
			float phi = TWO_PI * fract(jitter.y + float(i) * GOLDEN_RATIO_CONJUGATE);
			vec3 dir = sqrt(u) * (cos(phi)*t + sin(phi)*b) + sqrt(1.0-u)*world_normal;
			vec3 throughput = vec3(1.0);
			rayQueryEXT bounce;
			if (!has_transmissive) {
				rayQueryInitializeEXT(bounce, scene_tlas, gl_RayFlagsOpaqueEXT, 0x03u,
					world_pos + offset, t_min, dir, sun_ubo.gi.y);
				while (rayQueryProceedEXT(bounce)) {}
			} else {
				rayQueryInitializeEXT(bounce, scene_tlas, gl_RayFlagsNoneEXT, 0x03u,
					world_pos + offset, t_min, dir, sun_ubo.gi.y);
				float hit_t[MAX_TRANSMISSIVE_HITS];
				int hit_id[MAX_TRANSMISSIVE_HITS];
				vec3 hit_trans[MAX_TRANSMISSIVE_HITS];
				int hit_count = 0;
				int steps = 0;
				while (rayQueryProceedEXT(bounce)) {
					if (rayQueryGetIntersectionTypeEXT(bounce, false) != gl_RayQueryCandidateIntersectionTriangleEXT) {
						continue;
					}
					int inst_id = rayQueryGetIntersectionInstanceIdEXT(bounce, false);
					vec3 trans_rgb;
					if (!instance_transmission_of(inst_id, trans_rgb)) {
						rayQueryConfirmIntersectionEXT(bounce);
						continue;
					}
					float cand_t = rayQueryGetIntersectionTEXT(bounce, false);
					int existing = -1;
					for (int k = 0; k < hit_count; ++k) {
						if (hit_id[k] == inst_id) {
							existing = k;
							break;
						}
					}
					if (existing >= 0) {
						hit_t[existing] = min(hit_t[existing], cand_t);
					} else if (hit_count < max_trans_hits) {
						hit_t[hit_count] = cand_t;
						hit_id[hit_count] = inst_id;
						hit_trans[hit_count] = trans_rgb;
						hit_count++;
					} else {
						int far_idx = 0;
						for (int k = 1; k < hit_count; ++k) {
							if (hit_t[k] > hit_t[far_idx]) far_idx = k;
						}
						if (cand_t < hit_t[far_idx]) {
							hit_t[far_idx] = cand_t;
							hit_id[far_idx] = inst_id;
							hit_trans[far_idx] = trans_rgb;
						}
					}
					steps++;
					if (steps >= MAX_CANDIDATE_STEPS) {
						rayQueryTerminateEXT(bounce);
						break;
					}
				}
				if (rayQueryGetIntersectionTypeEXT(bounce, true) == gl_RayQueryCommittedIntersectionNoneEXT) continue;
				float opaque_dist = rayQueryGetIntersectionTEXT(bounce, true);
				for (int k = 0; k < hit_count; ++k) {
					if (hit_t[k] < opaque_dist) {
						throughput *= hit_trans[k];
					}
				}
			}
			if (rayQueryGetIntersectionTypeEXT(bounce, true) == gl_RayQueryCommittedIntersectionNoneEXT) continue;
			float dist = rayQueryGetIntersectionTEXT(bounce, true);
			vec3 view_dir = transpose(cam_basis) * dir;
			vec3 hit = view_pos + transpose(cam_basis) * offset + view_dir * dist;
			indirect += throughput * radiance_at(hit, view_dir, size) * (1.0 - smoothstep(0.8, 1.0, dist / sun_ubo.gi.y));
		}
		// Cosine-weighted sampling cancels the Lambertian cosine / pi.
		indirect *= sun_ubo.gi.x / float(count);
	}
	imageStore(visibility, site, vec4(ao * sun_vis, indirect));
}
