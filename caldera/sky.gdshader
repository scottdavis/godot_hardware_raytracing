shader_type sky;
uniform sampler2D clouds : repeat_enable, filter_linear_mipmap;
void sky() {
	vec3 d = EYEDIR;
	float h = clamp(d.y,0.0,1.0);
	float alignment = max(0.0,dot(d,LIGHT0_DIRECTION));
	vec3 haze = mix(vec3(0.36,0.22,0.26),vec3(1.8,0.49,0.12),pow(alignment,6.0));
	vec3 c = mix(haze,vec3(0.047,0.095,0.18),smoothstep(0.0,0.45,h));
	vec2 p = d.xz/(h+0.14);
	float plume = texture(clouds,p*0.19).r + 0.38*texture(clouds,p*0.48).r;
	c = mix(c,vec3(0.077,0.062,0.11)+haze*0.13,smoothstep(0.59,0.89,plume)*0.84);
	c += vec3(2.3,0.88,0.27)*pow(alignment,95.0);
	c += vec3(11.0,7.0,3.0)*smoothstep(0.99948,0.99962,alignment);
	COLOR = c;
}
