shader_type canvas_item;
render_mode unshaded;

// Map raw ray distances to a continuous depth palette. Negative values are misses.
void fragment() {
	float d = texture(TEXTURE, UV).r;
	float t = clamp((d - 3.0) * 0.5, 0.0, 1.0);
	vec3 near_color = vec3(0.74, 1.0, 0.88);
	vec3 mid_color = vec3(0.13, 0.66, 0.78);
	vec3 far_color = vec3(0.26, 0.13, 0.58);
	vec3 color = mix(near_color, mid_color, smoothstep(0.0, 0.55, t));
	color = mix(color, far_color, smoothstep(0.4, 1.0, t));
	COLOR = vec4(color, step(0.0, d));
}
