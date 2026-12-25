#[compute]
#version 460
#extension GL_EXT_ray_query : require

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform accelerationStructureEXT scene_tlas;
layout(r16f, set = 0, binding = 1) uniform restrict image2D visibility;
layout(set = 0, binding = 2) uniform sampler2D depth_tex;
layout(set = 0, binding = 3) uniform sampler2D normal_roughness_tex;

layout(push_constant, std430) uniform PushConstants {
	mat4 inverse_projection;
	vec4 camera_x;
	vec4 camera_y;
	vec4 camera_z;
	vec4 params; // x = radius, y = strength, z = bias, w = samples
} pc;

const float TWO_PI = 6.28318530717958647692;
const float GOLDEN_RATIO_CONJUGATE = 0.61803398874989484820;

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

void build_onb(vec3 n, out vec3 t, out vec3 b) {
	float s = (n.z >= 0.0) ? 1.0 : -1.0;
	float a = -1.0 / (s + n.z);
	float c = n.x * n.y * a;
	t = vec3(1.0 + s * n.x * n.x * a, s * c, -s * n.x);
	b = vec3(c, s + n.y * n.y * a, -n.y);
}

void main() {
	ivec2 size = imageSize(visibility);
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, size))) {
		return;
	}

	imageStore(visibility, pixel, vec4(1.0));
	float depth = texelFetch(depth_tex, pixel, 0).r;
	if (depth <= 0.0) {
		return;
	}

	float radius = pc.params.x;
	float strength = pc.params.y;
	float bias = pc.params.z;
	int sample_count = int(round(pc.params.w));
	if (radius <= 0.0 || strength <= 0.0 || sample_count <= 0) {
		return;
	}
	sample_count = min(sample_count, 256);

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

	float t_min = max(bias * 0.1, 1e-4);
	if (radius <= t_min) {
		return;
	}
	vec3 ray_origin = world_pos + world_normal * max(bias, 0.0);

	vec3 tangent;
	vec3 bitangent;
	build_onb(world_normal, tangent, bitangent);

	vec2 jitter = vec2(pcg2d(uvec2(pixel)) >> 8u) * (1.0 / 16777216.0);
	const uint ray_flags = gl_RayFlagsTerminateOnFirstHitEXT | gl_RayFlagsOpaqueEXT;

	float occluded = 0.0;
	float inv_samples = 1.0 / float(sample_count);

	for (int i = 0; i < sample_count; ++i) {
		float u1 = clamp((float(i) + jitter.x) * inv_samples, 0.0, 0.999999);
		float u2 = fract(jitter.y + float(i) * GOLDEN_RATIO_CONJUGATE);

		float r = sqrt(u1);
		float phi = TWO_PI * u2;
		vec3 local_dir = vec3(r * cos(phi), r * sin(phi), sqrt(max(0.0, 1.0 - u1)));
		vec3 ray_dir = normalize(tangent * local_dir.x + bitangent * local_dir.y + world_normal * local_dir.z);

		rayQueryEXT ray;
		rayQueryInitializeEXT(ray, scene_tlas, ray_flags, 0xFFu, ray_origin, t_min, ray_dir, radius);
		while (rayQueryProceedEXT(ray)) {}

		if (rayQueryGetIntersectionTypeEXT(ray, true) != gl_RayQueryCommittedIntersectionNoneEXT) {
			occluded += 1.0;
		}
	}

	float ao = clamp(1.0 - (occluded * inv_samples) * strength, 0.0, 1.0);
	imageStore(visibility, pixel, vec4(ao));
}
