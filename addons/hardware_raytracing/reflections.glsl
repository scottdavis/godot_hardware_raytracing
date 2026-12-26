#[compute]
#version 460
#extension GL_EXT_ray_query : require

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform accelerationStructureEXT scene_tlas;
layout(rgba16f, set = 0, binding = 1) uniform writeonly restrict image2D reflection;
layout(set = 0, binding = 2) uniform sampler2D depth_tex;
layout(set = 0, binding = 3) uniform sampler2D normal_roughness_tex;
layout(set = 0, binding = 4, std140) uniform SunParams {
	vec4 sun;          // xyz = normalized world direction toward sun, w = strength (0 = disabled)
	vec4 settings;     // x = tan(angular_radius), y = max ray distance, z = ray count (1..8), w = frame seed (0 = temporal off)
	vec4 gi;           // strength, maximum length, rays, pixel stride
	mat4 projection;
	vec4 reflections;  // x = strength (0..1), y = max ray distance, z = max_roughness, w = fallback instance count (0 = disabled)
	vec4 transparency; // x = active transmissive instance count (0 = opaque fast path), y = max hits (1..4), z = active surface material count (0 = dielectric fast path), w = active hit-attribute instance count (0 = flat fallback)
	vec4 refl_sun_dir; // xyz = normalized world direction toward primary directional light, w > 0.5 when enabled
	vec4 refl_sun_col; // rgb = linear directional light color * energy, w = active local point light count (0..4)
	vec4 refl_sky_amb; // rgb = linear upper hemisphere ambient irradiance, w > 0.5 when specular sky IBL enabled
	vec4 refl_gnd_amb; // rgb = linear lower hemisphere ground ambient irradiance, w = specular sky IBL multiplier (0 -> 1.0)
	vec4 refl_pt_pos[4]; // xyz = world pos, w = omni_range
	vec4 refl_pt_col[4]; // rgb = linear color * energy, w = omni_attenuation
} sun_ubo;
layout(rgba16f, set = 0, binding = 5) uniform readonly restrict image2D opaque_color;
layout(set = 0, binding = 6, std430) readonly buffer InstanceRadiance {
	vec4 entries[]; // rgb = linear approximate radiance, w = validity (> 0 when valid)
} instance_radiance;
layout(set = 0, binding = 7, std430) readonly buffer InstanceTransmission {
	vec4 entries[]; // rgb = linear per-channel transmission [0..1], w > 0.5 when transmissive
} instance_transmission;
layout(set = 0, binding = 8, std430) readonly buffer InstanceSurface {
	vec4 entries[]; // rgb = linear metal F0, w = metallic [0..1]
} instance_surface;
layout(set = 0, binding = 9, std430) readonly buffer HitInstances {
	uvec4 entries[]; // x = index_offset (uints, 0xFFFFFFFF if none), y = tri_count, z = vertex_offset, w = flags
} hit_instances;
layout(set = 0, binding = 10, std430) readonly buffer HitIndices {
	uint indices[];
} hit_indices;
layout(set = 0, binding = 11, std430) readonly buffer HitVertices {
	uvec4 vertices[]; // x = packUnorm4x8(albedo_srgb.rgb, metallic), y = packHalf2x16(emi.rg), z = packHalf2x16(emi.b, signed_roughness), w = packSnorm2x16(oct_normal)
} hit_vertices;

layout(push_constant, std430) uniform PushConstants {
	mat4 inverse_projection;
	vec4 camera_x;
	vec4 camera_y;
	vec4 camera_z;
	vec4 params; // x = radius, y = strength, z = bias, w = samples
} pc;

const float DIELECTRIC_F0 = 0.04;
const float MAX_RADIANCE = 12.0;
const int MAX_TRANSMISSIVE_HITS = 4;
const int MAX_CANDIDATE_STEPS = 16;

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

vec3 srgb_to_linear_rgb(vec3 c) {
	return mix(c / 12.92, pow(max((c + 0.055) / 1.055, vec3(0.0)), vec3(2.4)), step(vec3(0.04045), c));
}

vec2 oct_sign_not_zero(vec2 v) {
	return vec2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
}

vec3 oct_decode(vec2 e) {
	e = clamp(e, vec2(-1.0), vec2(1.0));
	vec3 n = vec3(e.xy, 1.0 - abs(e.x) - abs(e.y));
	if (n.z < 0.0) {
		n.xy = (1.0 - abs(n.yx)) * oct_sign_not_zero(n.xy);
	}
	float len2 = dot(n, n);
	return len2 > 1e-12 ? n * inversesqrt(len2) : vec3(0.0, 1.0, 0.0);
}

vec3 eval_ggx_spec(vec3 N, vec3 V, vec3 L, float ndotv, float ndotl, float roughness, vec3 f0, vec3 light_rad) {
	vec3 h_raw = L + V;
	float h_len2 = dot(h_raw, h_raw);
	if (h_len2 < 1e-8) {
		return vec3(0.0);
	}
	vec3 H = h_raw * inversesqrt(h_len2);
	float ndoth = max(dot(N, H), 0.0);
	float vdoth = clamp(dot(V, H), 0.0, 1.0);
	float a = max(roughness * roughness, 0.02);
	float a2 = a * a;
	float d_denom = ndoth * ndoth * (a2 - 1.0) + 1.0;
	float D = a2 / max(3.14159265 * d_denom * d_denom, 1e-4);
	float k = (roughness + 1.0);
	k = (k * k) * 0.125;
	float gv = ndotv / max(ndotv * (1.0 - k) + k, 1e-4);
	float gl = ndotl / max(ndotl * (1.0 - k) + k, 1e-4);
	float om = 1.0 - vdoth;
	float om2 = om * om;
	vec3 F = f0 + (vec3(1.0) - f0) * (om2 * om2 * om);
	vec3 spec = (D * gv * gl) * F / max(4.0 * ndotv * ndotl, 1e-4);
	return min(spec * ndotl * light_rad, vec3(4.0));
}

// Per-hit barycentric vertex-attribute shading for animated characters and detailed proxies.
// Returns true and writes linear HDR radiance when the hit instance supplies per-hit geometry attributes.
bool shade_hit_attributes(int instance_id, int prim_id_signed, vec2 bary, mat4x3 o2w, vec3 hit_world, vec3 world_refl, out vec3 out_rad) {
	out_rad = vec3(0.0);
	if (instance_id < 0 || prim_id_signed < 0) {
		return false;
	}
	float count_f = sun_ubo.transparency.w;
	if (isnan(count_f) || isinf(count_f) || count_f <= 0.5) {
		return false;
	}
	int inst_buf_len = hit_instances.entries.length();
	if (inst_buf_len <= 0) {
		return false;
	}
	int active_count = (count_f >= float(inst_buf_len))
		? inst_buf_len
		: min(int(floor(count_f + 0.5)), inst_buf_len);
	if (instance_id >= active_count) {
		return false;
	}
	uvec4 hi = hit_instances.entries[instance_id];
	if ((hi.w & 1u) == 0u || hi.x == 0xFFFFFFFFu || hi.y == 0u) {
		return false;
	}
	uint prim_id = uint(prim_id_signed);
	if (prim_id >= hi.y) {
		return false;
	}
	uint base_idx = hi.x + prim_id * 3u;
	uint idx_len = uint(hit_indices.indices.length());
	if (base_idx + 2u >= idx_len) {
		return false;
	}
	uint vert_len = uint(hit_vertices.vertices.length());
	uint i0 = hi.z + hit_indices.indices[base_idx + 0u];
	uint i1 = hi.z + hit_indices.indices[base_idx + 1u];
	uint i2 = hi.z + hit_indices.indices[base_idx + 2u];
	if (i0 >= vert_len || i1 >= vert_len || i2 >= vert_len) {
		return false;
	}

	uvec4 v0 = hit_vertices.vertices[i0];
	uvec4 v1 = hit_vertices.vertices[i1];
	uvec4 v2 = hit_vertices.vertices[i2];

	float w1 = clamp(bary.x, 0.0, 1.0);
	float w2 = clamp(bary.y, 0.0, 1.0);
	float w0 = max(1.0 - w1 - w2, 0.0);
	float wsum = max(w0 + w1 + w2, 1e-6);
	w0 /= wsum;
	w1 /= wsum;
	w2 /= wsum;

	vec4 am0 = unpackUnorm4x8(v0.x);
	vec4 am1 = unpackUnorm4x8(v1.x);
	vec4 am2 = unpackUnorm4x8(v2.x);
	vec3 albedo_lin = w0 * srgb_to_linear_rgb(am0.rgb)
		+ w1 * srgb_to_linear_rgb(am1.rgb)
		+ w2 * srgb_to_linear_rgb(am2.rgb);
	float metallic = clamp(w0 * am0.a + w1 * am1.a + w2 * am2.a, 0.0, 1.0);

	vec2 er0 = unpackHalf2x16(v0.y);
	vec2 er1 = unpackHalf2x16(v1.y);
	vec2 er2 = unpackHalf2x16(v2.y);
	vec2 eb0 = unpackHalf2x16(v0.z);
	vec2 eb1 = unpackHalf2x16(v1.z);
	vec2 eb2 = unpackHalf2x16(v2.z);
	vec3 emission_lin = max(
		w0 * vec3(er0, eb0.x) + w1 * vec3(er1, eb1.x) + w2 * vec3(er2, eb2.x),
		vec3(0.0)
	);
	float unshaded_w = w0 * step(eb0.y, 0.0) + w1 * step(eb1.y, 0.0) + w2 * step(eb2.y, 0.0);
	float roughness = clamp(w0 * abs(eb0.y) + w1 * abs(eb1.y) + w2 * abs(eb2.y), 0.04, 1.0);

	if (unshaded_w > 0.5) {
		vec3 unlit = albedo_lin + emission_lin;
		out_rad = (any(isnan(unlit)) || any(isinf(unlit))) ? vec3(0.0) : clamp(unlit, vec3(0.0), vec3(MAX_RADIANCE));
		return true;
	}

	vec3 ln0 = oct_decode(unpackSnorm2x16(v0.w));
	vec3 ln1 = oct_decode(unpackSnorm2x16(v1.w));
	vec3 ln2 = oct_decode(unpackSnorm2x16(v2.w));
	vec3 local_n = w0 * ln0 + w1 * ln1 + w2 * ln2;

	mat3 basis = mat3(o2w[0], o2w[1], o2w[2]);
	float det = determinant(basis);
	mat3 nmat = (abs(det) > 1e-8) ? transpose(inverse(basis)) : basis;
	vec3 N = nmat * local_n;
	float nlen2 = dot(N, N);
	N = (nlen2 > 1e-12) ? (N * inversesqrt(nlen2)) : vec3(0.0, 1.0, 0.0);

	vec3 V = -world_refl;
	bool is_double_sided = (hi.w & 2u) != 0u;
	if (dot(N, V) < 0.0) {
		N = -N;
		if (is_double_sided) {
			albedo_lin *= 0.55;
		}
	}
	float ndotv_hit = clamp(dot(N, V), 0.05, 1.0);

	vec3 diffuse_col = albedo_lin * (1.0 - metallic);
	vec3 f0_hit = mix(vec3(DIELECTRIC_F0), albedo_lin, metallic);

	vec3 sky_amb = max(sun_ubo.refl_sky_amb.rgb, vec3(0.0));
	vec3 gnd_amb = max(sun_ubo.refl_gnd_amb.rgb, vec3(0.0));
	float hemi = 0.5 + 0.5 * N.y;
	vec3 amb_irr = mix(gnd_amb, sky_amb, hemi);
	vec3 total = diffuse_col * amb_irr;

	// Environment specular IBL for metallic armor, brass trim, and smooth surfaces.
	// Strictly zero when scene ambient is dark (no fake glow in darkness).
	if (sun_ubo.refl_sky_amb.w > 0.5 && (any(greaterThan(sky_amb, vec3(0.0))) || any(greaterThan(gnd_amb, vec3(0.0))))) {
		vec3 R_env = reflect(-V, N);
		float r_hemi = smoothstep(-0.35, 0.55, R_env.y);
		float ibl_mult = (sun_ubo.refl_gnd_amb.w > 0.01) ? clamp(sun_ubo.refl_gnd_amb.w, 0.0, 3.0) : 1.0;
		vec3 env_spec = mix(gnd_amb * 1.15, sky_amb * 1.65, r_hemi) * ibl_mult;
		env_spec = mix(env_spec, amb_irr * ibl_mult, roughness * roughness);
		float om_h = 1.0 - ndotv_hit;
		float om_h2 = om_h * om_h;
		vec3 F_ibl = f0_hit + (max(vec3(1.0 - roughness), f0_hit) - f0_hit) * (om_h2 * om_h2 * om_h);
		total += env_spec * F_ibl * (1.0 - 0.40 * roughness);
	}

	// Primary directional light (sun / moon) with 1 static-world shadow query (mask 0x01u).
	vec3 sun_col = max(sun_ubo.refl_sun_col.rgb, vec3(0.0));
	if (sun_ubo.refl_sun_dir.w > 0.5 && any(greaterThan(sun_col, vec3(0.0)))) {
		vec3 L = sun_ubo.refl_sun_dir.xyz;
		float l_len2 = dot(L, L);
		if (l_len2 > 1e-6) {
			L *= inversesqrt(l_len2);
			float ndotl = max(dot(N, L), 0.0);
			if (ndotl > 0.0) {
				float sun_vis = 1.0;
				rayQueryEXT sh_ray;
				rayQueryInitializeEXT(sh_ray, scene_tlas, gl_RayFlagsTerminateOnFirstHitEXT | gl_RayFlagsOpaqueEXT, 0x01u, hit_world + N * 0.03, 0.01, L, 24.0);
				while (rayQueryProceedEXT(sh_ray)) {}
				if (rayQueryGetIntersectionTypeEXT(sh_ray, true) != gl_RayQueryCommittedIntersectionNoneEXT) {
					sun_vis = 0.0;
				}
				if (sun_vis > 0.0) {
					vec3 l_rad = sun_col * sun_vis;
					total += diffuse_col * l_rad * ndotl;
					total += eval_ggx_spec(N, V, L, ndotv_hit, ndotl, roughness, f0_hit, l_rad);
				}
			}
		}
	}

	// Local point lights (forges, torches, lamps, lanterns).
	int pt_count = clamp(int(round(sun_ubo.refl_sun_col.w)), 0, 4);
	for (int li = 0; li < pt_count; ++li) {
		vec3 to_l = sun_ubo.refl_pt_pos[li].xyz - hit_world;
		float range = sun_ubo.refl_pt_pos[li].w;
		float d2 = dot(to_l, to_l);
		if (range > 0.0 && d2 > 1e-6 && d2 < range * range) {
			float d = sqrt(d2);
			vec3 L = to_l / d;
			float ndotl = max(dot(N, L), 0.0);
			if (ndotl > 0.0) {
				float norm_d = clamp(d / range, 0.0, 1.0);
				float atten = pow(max(1.0 - norm_d * norm_d, 0.0), max(sun_ubo.refl_pt_col[li].w, 0.05));
				atten /= (1.0 + 0.12 * d2);
				vec3 l_rad = max(sun_ubo.refl_pt_col[li].rgb, vec3(0.0)) * atten;
				total += diffuse_col * l_rad * ndotl;
				total += eval_ggx_spec(N, V, L, ndotv_hit, ndotl, roughness, f0_hit, l_rad);
			}
		}
	}

	total += emission_lin;
	if (any(isnan(total)) || any(isinf(total))) {
		out_rad = vec3(0.0);
	} else {
		out_rad = clamp(total, vec3(0.0), vec3(MAX_RADIANCE));
	}
	return true;
}

vec4 instance_surface_of(int instance_id) {
	vec4 dielectric = vec4(DIELECTRIC_F0, DIELECTRIC_F0, DIELECTRIC_F0, 0.0);
	if (instance_id < 0) {
		return dielectric;
	}
	float count_f = sun_ubo.transparency.z;
	if (isnan(count_f) || isinf(count_f) || count_f <= 0.0) {
		return dielectric;
	}
	int buffer_len = instance_surface.entries.length();
	if (buffer_len <= 0) {
		return dielectric;
	}
	int active_count = (count_f >= float(buffer_len))
		? buffer_len
		: min(int(floor(count_f + 0.5)), buffer_len);
	if (active_count <= 0 || instance_id >= active_count) {
		return dielectric;
	}
	vec4 entry = instance_surface.entries[instance_id];
	if (any(isnan(entry)) || any(isinf(entry))) {
		return dielectric;
	}
	float m = clamp(entry.w, 0.0, 1.0);
	if (m <= 0.01) {
		return dielectric;
	}
	return vec4(clamp(entry.rgb, vec3(0.0), vec3(1.0)), m);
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
	bool has_transmissive = sun_ubo.transparency.x > 0.5;
	vec3 radiance = vec3(0.0);

	if (!has_transmissive) {
		rayQueryEXT ray;
		rayQueryInitializeEXT(ray, scene_tlas, gl_RayFlagsOpaqueEXT, 0x07u, ray_origin, t_min, world_refl, max_dist);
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

		radiance = screen_radiance * edge_fade;
		float fallback_weight = 1.0 - edge_fade;
		if (fallback_weight > 0.0) {
			int instance_id = rayQueryGetIntersectionInstanceIdEXT(ray, true);
			vec3 hit_world = ray_origin + world_refl * dist;
			vec3 shaded_rad;
			if (shade_hit_attributes(
				instance_id,
				rayQueryGetIntersectionPrimitiveIndexEXT(ray, true),
				rayQueryGetIntersectionBarycentricsEXT(ray, true),
				rayQueryGetIntersectionObjectToWorldEXT(ray, true),
				hit_world,
				world_refl,
				shaded_rad
			)) {
				radiance += shaded_rad * fallback_weight;
			} else {
				float fallback_valid;
				vec3 fallback_radiance = instance_fallback_radiance(instance_id, fallback_valid);
				radiance += fallback_radiance * (fallback_valid * fallback_weight);
			}
		}
		radiance = clamp(radiance, vec3(0.0), vec3(MAX_RADIANCE)) * dist_fade;
	} else {
		int max_trans_hits = clamp(int(round(sun_ubo.transparency.y)), 1, MAX_TRANSMISSIVE_HITS);
		rayQueryEXT ray;
		rayQueryInitializeEXT(ray, scene_tlas, gl_RayFlagsNoneEXT, 0x07u, ray_origin, t_min, world_refl, max_dist);
		float hit_t[MAX_TRANSMISSIVE_HITS];
		int hit_id[MAX_TRANSMISSIVE_HITS];
		vec3 hit_trans[MAX_TRANSMISSIVE_HITS];
		int hit_count = 0;
		int steps = 0;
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
			float cand_t = rayQueryGetIntersectionTEXT(ray, false);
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
				rayQueryTerminateEXT(ray);
				break;
			}
		}

		bool has_opaque = (rayQueryGetIntersectionTypeEXT(ray, true) != gl_RayQueryCommittedIntersectionNoneEXT);
		float opaque_dist = has_opaque ? rayQueryGetIntersectionTEXT(ray, true) : max_dist;

		// Keep only transmissive surfaces strictly in front of any opaque hit.
		int front_count = 0;
		for (int k = 0; k < hit_count; ++k) {
			if (hit_t[k] < opaque_dist) {
				if (front_count != k) {
					hit_t[front_count] = hit_t[k];
					hit_id[front_count] = hit_id[k];
					hit_trans[front_count] = hit_trans[k];
				}
				front_count++;
			}
		}

		// Sort front transmissive hits nearest-to-farthest for front-to-back compositing.
		for (int i = 1; i < front_count; ++i) {
			float kt = hit_t[i];
			int kid = hit_id[i];
			vec3 ktr = hit_trans[i];
			int j = i - 1;
			while (j >= 0 && hit_t[j] > kt) {
				hit_t[j + 1] = hit_t[j];
				hit_id[j + 1] = hit_id[j];
				hit_trans[j + 1] = hit_trans[j];
				j--;
			}
			hit_t[j + 1] = kt;
			hit_id[j + 1] = kid;
			hit_trans[j + 1] = ktr;
		}

		vec3 throughput = vec3(1.0);
		for (int k = 0; k < front_count; ++k) {
			float dist_fade_k = 1.0 - smoothstep(0.8, 1.0, clamp(hit_t[k] / max_dist, 0.0, 1.0));
			if (dist_fade_k > 0.0) {
				float fallback_valid_k;
				vec3 surf_rad = instance_fallback_radiance(hit_id[k], fallback_valid_k);
				if (fallback_valid_k > 0.0) {
					vec3 opacity_rgb = clamp(vec3(1.0) - hit_trans[k], vec3(0.0), vec3(1.0));
					radiance += throughput * surf_rad * opacity_rgb * (fallback_valid_k * dist_fade_k);
				}
			}
			throughput *= hit_trans[k];
		}

		if (has_opaque) {
			float dist_fade = 1.0 - smoothstep(0.8, 1.0, clamp(opaque_dist / max_dist, 0.0, 1.0));
			if (dist_fade > 0.0) {
				vec3 hit = view_pos + view_normal * normal_bias + view_refl * opaque_dist;
				float edge_fade;
				vec3 screen_radiance = radiance_at(hit, view_refl, is_ortho, size, edge_fade);

				vec3 opaque_rad = screen_radiance * edge_fade;
				float fallback_weight = 1.0 - edge_fade;
				if (fallback_weight > 0.0) {
					int instance_id = rayQueryGetIntersectionInstanceIdEXT(ray, true);
					vec3 hit_world = ray_origin + world_refl * opaque_dist;
					vec3 shaded_rad;
					if (shade_hit_attributes(
						instance_id,
						rayQueryGetIntersectionPrimitiveIndexEXT(ray, true),
						rayQueryGetIntersectionBarycentricsEXT(ray, true),
						rayQueryGetIntersectionObjectToWorldEXT(ray, true),
						hit_world,
						world_refl,
						shaded_rad
					)) {
						opaque_rad += shaded_rad * fallback_weight;
					} else {
						float fallback_valid;
						vec3 fallback_radiance = instance_fallback_radiance(instance_id, fallback_valid);
						opaque_rad += fallback_radiance * (fallback_valid * fallback_weight);
					}
				}
				radiance += throughput * clamp(opaque_rad, vec3(0.0), vec3(MAX_RADIANCE)) * dist_fade;
			}
		}
		radiance = clamp(radiance, vec3(0.0), vec3(MAX_RADIANCE));
	}

	if (!any(greaterThan(radiance, vec3(0.0)))) {
		return;
	}

	// Identify the receiving opaque surface (static world or metallic character armor)
	// via a tiny primary ray straddling world_pos along the camera view ray when the
	// scene contains any metallic instances. Dielectrics skip this query entirely.
	vec3 surface_f0 = vec3(DIELECTRIC_F0);
	float metallic = 0.0;
	if (sun_ubo.transparency.z > 0.5) {
		vec3 view_world_dir = -normalize(cam_basis * view_dir);
		float view_dist = is_ortho ? 1.0 : length(view_pos);
		float probe_span = clamp(max(0.04, view_dist * 0.015), 0.04, 0.45);
		vec3 probe_origin = world_pos - view_world_dir * probe_span;
		rayQueryEXT id_ray;
		rayQueryInitializeEXT(id_ray, scene_tlas, gl_RayFlagsOpaqueEXT, 0x05u, probe_origin, 0.0, view_world_dir, probe_span * 2.0);
		while (rayQueryProceedEXT(id_ray)) {}
		if (rayQueryGetIntersectionTypeEXT(id_ray, true) != gl_RayQueryCommittedIntersectionNoneEXT) {
			vec4 surf = instance_surface_of(rayQueryGetIntersectionInstanceIdEXT(id_ray, true));
			surface_f0 = surf.rgb;
			metallic = surf.w;
		}
	}

	vec3 f0 = mix(vec3(DIELECTRIC_F0), surface_f0, metallic);
	float one_minus_ndotv = 1.0 - ndotv;
	float om2 = one_minus_ndotv * one_minus_ndotv;
	float om5 = om2 * om2 * one_minus_ndotv;
	vec3 fresnel = f0 + (max(vec3(1.0 - roughness), f0) - f0) * om5;

	float diel_weight = (1.0 - smoothstep(0.0, max_roughness, roughness)) * (1.0 - roughness);
	float metal_feather = 1.0 - smoothstep(max_roughness * 0.85, max_roughness, roughness);
	float metal_weight = metal_feather * (1.0 - roughness);
	float rough_weight = mix(diel_weight, metal_weight, metallic);

	vec3 reflected = radiance * (strength * rough_weight) * fresnel;
	imageStore(reflection, pixel, vec4(reflected, 0.0));
}
