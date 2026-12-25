shader_type spatial;
uniform sampler2D strata : repeat_enable, filter_linear_mipmap_anisotropic;
uniform bool bed = false;
uniform float phase = 0.0;
varying vec3 pos;
varying vec3 wn;

void vertex() {
	pos = (MODEL_MATRIX * vec4(VERTEX,1.0)).xyz;
	wn = MODEL_NORMAL_MATRIX * NORMAL;
}

float grain(vec3 p, vec3 w) {
	return dot(w,vec3(texture(strata,p.zy).r,texture(strata,p.xz).r,texture(strata,p.xy).r));
}

void fragment() {
	vec3 w = pow(abs(normalize(wn)),vec3(5.0));
	w /= max(w.x+w.y+w.z,0.001);
	float macro = grain(pos*0.125,w);
	float medium = grain(pos*0.83,w);
	float fine = grain(pos*4.6,w);
	float veins = abs(sin(pos.y*10.0+pos.x*2.6-pos.z*1.3+macro*7.0+medium*0.95));
	float seam = 1.0-smoothstep(0.015,0.13,veins);
	float dust = smoothstep(0.31,0.84,wn.y+0.7*(macro-0.5));
	vec3 stone = mix(vec3(0.025,0.031,0.049),vec3(0.19,0.155,0.135),dust);
	stone *= max(0.22,0.95+1.4*(macro-0.5)+1.65*(medium-0.5)+1.1*(fine-0.5));
	stone += seam*vec3(0.067,0.045,0.031)*smoothstep(0.38,0.57,medium);
	float height = macro*0.12+medium*0.043+fine*0.008-seam*0.001;
	ROUGHNESS = clamp(0.34 + dust*0.34 + (medium-0.5)*0.8,0.18,0.9);
	METALLIC = 0.14;
	if (bed) {
		float flow = texture(strata,pos.xz*0.21+vec2(0.0,phase*0.006)).r;
		float warp = sin(pos.z*0.74+0.5)*1.45+sin(pos.z*1.7)*0.32;
		float channel = abs(pos.x-1.65-warp+2.1*(macro-0.5)+0.85*(medium-0.5));
		float melt = 1.0-smoothstep(0.32,0.94,channel+0.9*(medium-0.5));
		float cracks = 1.0-smoothstep(0.002,0.023,abs(macro+medium*0.21-0.59));
		float heat = clamp(melt*(0.7+(flow-0.5)*2.4+(fine-0.5)*0.65)+cracks*0.52*smoothstep(0.34,0.64,flow),0.0,1.0);
		EMISSION = vec3(4.2,0.12,0.003)*heat*heat+vec3(4.0,1.25,0.055)*pow(heat,6.0);
		stone *= 0.46;
		ROUGHNESS = 0.8 + 0.15 * medium;
		METALLIC = 0.0;
		SPECULAR = 0.12;
		height *= 1.4-melt;
	}
	// Surface gradient from the same world-space strata on every mesh.
	vec3 dx = dFdx(VERTEX), dy = dFdy(VERTEX);
	vec3 r1 = cross(dy,NORMAL), r2 = cross(NORMAL,dx);
	float det = dot(dx,r1);
	vec3 grad = (dFdx(height)*r1+dFdy(height)*r2)*sign(det);
	NORMAL = normalize(max(abs(det),1e-8)*NORMAL-grad*0.32);
	ALBEDO = stone;
}
