shader_type spatial;
uniform sampler2D strata : repeat_enable, filter_linear_mipmap_anisotropic;
uniform bool bed = false;
uniform bool floater = false;
uniform float phase = 0.0;
varying vec3 pos;
varying vec3 wn;
varying vec3 tri_n;

void vertex() {
	vec3 world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	wn = MODEL_NORMAL_MATRIX * NORMAL;
	if (floater) {
		float scale_est = max(length(MODEL_MATRIX[0].xyz), 0.25);
		pos = VERTEX * scale_est;
		tri_n = NORMAL;
	} else {
		pos = world_pos;
		tri_n = wn;
	}
}

float grain(vec3 p, vec3 w) {
	return dot(w, vec3(texture(strata, p.zy).r, texture(strata, p.xz).r, texture(strata, p.xy).r));
}

void fragment() {
	vec3 w = pow(abs(normalize(tri_n)), vec3(5.0));
	w /= max(w.x + w.y + w.z, 0.001);
	float macro = grain(pos * 0.125, w);
	float medium = grain(pos * 0.83, w);
	float fine = grain(pos * 4.6, w);
	float veins = abs(sin(pos.y * 10.0 + pos.x * 2.6 - pos.z * 1.3 + macro * 7.0 + medium * 0.95));
	float seam = 1.0 - smoothstep(0.015, 0.13, veins);
	float up_factor = floater ? tri_n.y * 0.45 : wn.y;
	float dust = smoothstep(0.31, 0.84, up_factor + 0.7 * (macro - 0.5));
	vec3 stone = mix(vec3(0.025, 0.031, 0.049), vec3(0.19, 0.155, 0.135), dust);
	stone *= max(0.22, 0.95 + 1.4 * (macro - 0.5) + 1.65 * (medium - 0.5) + 1.1 * (fine - 0.5));
	stone += seam * vec3(0.067, 0.045, 0.031) * smoothstep(0.38, 0.57, medium);
	float height = macro * 0.12 + medium * 0.043 + fine * 0.008 - seam * 0.001;
	float polished = 1.0 - smoothstep(0.08, 0.55, dust);
	float obsidian_rough = clamp(0.07 + (medium - 0.5) * 0.12 + seam * 0.20, 0.04, 0.32);
	float dusty_rough = clamp(0.64 + (medium - 0.5) * 0.44, 0.44, 0.9);
	ROUGHNESS = mix(dusty_rough, obsidian_rough, polished);
	METALLIC = mix(0.10, 0.22, polished);
	SPECULAR = mix(0.45, 0.65, polished);
	float bump_strength = mix(0.32, 0.16, polished);
	if (floater) {
		stone *= 0.64;
		ROUGHNESS = clamp(0.46 + (medium - 0.5) * 0.55, 0.26, 0.88);
		METALLIC = 0.08;
		SPECULAR = 0.5;
		bump_strength = 0.32;
	} else if (bed) {
		float warp = sin(pos.z * 0.74 + 0.5) * 1.45 + sin(pos.z * 1.7) * 0.32;
		float stream_u = pos.x - 1.65 - warp;
		float bank_offset = 2.1 * (macro - 0.5) + 0.85 * (medium - 0.5);
		float channel = abs(stream_u + bank_offset);
		float melt = 1.0 - smoothstep(0.32, 0.94, channel + 0.9 * (medium - 0.5));
		float core = 1.0 - smoothstep(0.0, 0.95, abs(stream_u));
		// Parabolic lag bows crust arcs downstream (+Z, toward camera) while advecting at 0.58 m/s.
		float chevron = stream_u * stream_u * 0.38;
		float swirl = texture(strata, vec2(stream_u * 0.09 + 0.17, (pos.z - phase * 0.44) * 0.08)).r - 0.5;
		vec2 crust_uv = vec2(stream_u * 0.16 + swirl * 0.14, (pos.z + chevron - phase * 0.58) * 0.11);
		float crust_a = texture(strata, crust_uv).r;
		float crust_b = texture(strata, crust_uv * vec2(2.3, 1.9) + vec2(0.37, 0.19)).r;
		float rope = texture(strata, vec2(stream_u * 0.24 + swirl * 0.22, (pos.z + chevron * 1.45 - phase * 0.64) * 0.34)).r;
		float plate_field = crust_a * 0.72 + crust_b * 0.28;
		float crust_threshold = mix(0.45, 0.53, melt * (0.65 + 0.35 * core));
		float crust_plate = smoothstep(crust_threshold - 0.045, crust_threshold + 0.045, plate_field);
		vec2 magma_uv = vec2(stream_u * 0.19 - swirl * 0.16, (pos.z + chevron * 0.65 - phase * 0.84) * 0.14);
		float magma_surge = texture(strata, magma_uv).r;
		float magma_fine = texture(strata, magma_uv * 2.6 + vec2(0.53, 0.29)).r;
		float open_magma = clamp(0.72 + (magma_surge - 0.5) * 1.15 + (magma_fine - 0.5) * 0.45 + (rope - 0.5) * 0.32, 0.28, 1.0);
		float raft_crack = 1.0 - smoothstep(0.012, 0.052, abs(crust_b - 0.49));
		float crust_glow = 0.05 + 0.10 * magma_surge + raft_crack * 0.46;
		float stream_heat = mix(open_magma, crust_glow, crust_plate);
		float cracks = 1.0 - smoothstep(0.002, 0.023, abs(macro + medium * 0.21 - 0.59));
		float bank_heat = 1.0 - smoothstep(0.6, 4.2, channel);
		float crack_heat = cracks * (0.28 + 0.32 * bank_heat) * smoothstep(0.30, 0.66, macro + 0.3 * (medium - 0.5));
		float heat = clamp(max(melt * stream_heat, crack_heat), 0.0, 1.0);
		EMISSION = vec3(5.6, 0.22, 0.006) * heat * heat + vec3(6.4, 2.05, 0.10) * pow(heat, 5.0);
		vec3 crust_stone = mix(vec3(0.018, 0.015, 0.018), vec3(0.045, 0.038, 0.040), rope);
		stone = mix(stone * 0.46, crust_stone, melt);
		float crust_rough = mix(0.28, 0.56 - 0.16 * rope, crust_plate);
		ROUGHNESS = mix(0.8 + 0.15 * medium, crust_rough, melt);
		METALLIC = 0.0;
		SPECULAR = mix(0.12, mix(0.22, 0.42, crust_plate), melt);
		float lava_height = crust_plate * (0.095 + 0.035 * crust_b) + rope * 0.028;
		height = mix(height * 1.4, lava_height, melt);
		bump_strength = 0.32;
	}
	// Surface gradient from the same world-space strata on every mesh.
	vec3 dx = dFdx(VERTEX), dy = dFdy(VERTEX);
	vec3 r1 = cross(dy, NORMAL), r2 = cross(NORMAL, dx);
	float det = dot(dx, r1);
	vec3 grad = (dFdx(height) * r1 + dFdy(height) * r2) * sign(det);
	NORMAL = normalize(max(abs(det), 1e-8) * NORMAL - grad * bump_strength);
	ALBEDO = stone;
}
