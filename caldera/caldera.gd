extends Node3D

# The demo owns these resources. The addon has no dependency on the scene.
const MODELS := [preload("boulder.glb"), preload("split.glb"), preload("fin.glb"),
	preload("ridge.glb"), preload("flake.glb"), preload("scree.glb")]
var _rocks: Array[Mesh] = []
var _rng := RandomNumberGenerator.new()
var _stone := ShaderMaterial.new()
var _bed := ShaderMaterial.new()
var _sun: DirectionalLight3D
var _glows: Array[OmniLight3D] = []

func build(environment: WorldEnvironment, key: DirectionalLight3D, fill: DirectionalLight3D) -> void:
	_rng.seed = 81928
	var noise := FastNoiseLite.new()
	noise.frequency = 0.011
	noise.fractal_octaves = 6
	noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	var pixels := noise.get_seamless_image(768, 768, false, false, 0.12)
	pixels.generate_mipmaps()
	var texture := ImageTexture.create_from_image(pixels)
	_stone.shader = preload("stone.gdshader")
	_stone.set_shader_parameter("strata", texture)
	_bed = _stone.duplicate()
	_bed.set_shader_parameter("bed", true)
	for model: PackedScene in MODELS:
		var node := model.instantiate()
		var visual := node.find_children("*", "MeshInstance3D", true, false)[0] as MeshInstance3D
		_rocks.append(visual.mesh)
		node.free()
	var floor_mesh := PlaneMesh.new()
	floor_mesh.size = Vector2(140, 140)
	var ground := MeshInstance3D.new()
	ground.mesh = floor_mesh
	ground.material_override = _bed
	add_child(ground)
	# Broken rock on the left bank, with the stream winding into the rift.
	_place(1, -1.35, -0.5, 1.18, -0.52)
	_place(0, -0.4, 0.83, 0.74, 1.6)
	_place(0, -3.25, 1.24, 0.95, -0.4)
	_place(2, -3.4, -2.85, 1.0, 0.55)
	_place(2, 4.8, -2.8, 1.22, -0.7)
	_place(1, 5.0, 0.48, 0.9, 0.3)
	_place(3, -6.7, -4.8, 1.02, -1.24)
	_place(0, 3.95, 2.8, 0.84, 1.2)
	for i in 220:
		var x := _rng.randf_range(-6.0, 6.0)
		var z := _rng.randf_range(-8.0, 5.0)
		var bank := absf(x - 1.65 - sin(z * 0.74 + 0.5) * 1.45)
		if bank > 0.5:
			_place(4 + i % 2, x, z, 0.05 + pow(_rng.randf(), 3) * 0.39, _rng.randf() * TAU)
	for i in 78:
		var a := _rng.randf() * TAU
		var r := _rng.randf_range(12.0, 49.0)
		var scale_factor := _rng.randf_range(0.8, 2.7) * r / 21.0
		if absf(a - PI) < 0.48:
			scale_factor *= 0.13
		_place(2 + i % 2, sin(a)*r, cos(a)*r, scale_factor, a + _rng.randf())
	_place(2, 0.45, -14, 0.65, 1.05)
	_place(3, 7.3, -19, 0.95, 0.2)
	_place(2, 7.55, -16, 1.17, -0.1)
	_place(1, 1.4, -8, 0.65, 0.8)
	_sun = key
	key.light_color = Color("ffcf91")
	key.light_energy = 2.2
	fill.light_color = Color("84bcff")
	fill.light_energy = 0.48
	fill.rotation_degrees = Vector3(-33, 53, 0)
	var sky_mat := ShaderMaterial.new()
	sky_mat.shader = preload("sky.gdshader")
	sky_mat.set_shader_parameter("clouds", texture)
	var env := environment.environment.duplicate() as Environment
	env.sky = Sky.new()
	env.sky.sky_material = sky_mat
	env.sky.process_mode = Sky.PROCESS_MODE_REALTIME
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color("92b8ee")
	env.ambient_light_energy = 0.29
	env.ambient_light_sky_contribution = 0.0
	env.fog_enabled = true
	env.fog_density = 0.024
	env.fog_sky_affect = 0.06
	env.fog_light_color = Color("776989")
	env.fog_light_energy = 0.74
	env.fog_sun_scatter = 0.008
	env.glow_enabled = true
	env.glow_intensity = 0.54
	env.glow_bloom = 0.08
	env.tonemap_mode = Environment.TONE_MAPPER_ACES
	environment.environment = env
	for i in 8:
		var z := 4.0 - i * 1.8
		var lamp := OmniLight3D.new()
		lamp.position = Vector3(1.65 + sin(z*0.74+0.5)*1.45, 0.36, z)
		lamp.omni_range = 3.25
		lamp.light_color = Color("ff510d")
		lamp.light_specular = 0.45
		_glows.append(lamp)
		add_child(lamp)
	animate(0)

func _place(index: int, x: float, z: float, factor: float, yaw: float) -> void:
	var rock := MeshInstance3D.new()
	rock.mesh = _rocks[index]
	rock.material_override = _stone
	rock.position = Vector3(x, -factor * 0.035, z)
	rock.rotation.y = yaw
	rock.scale = Vector3(factor, factor * _rng.randf_range(0.86, 1.1), factor)
	add_child(rock)

func animate(seconds: float) -> void:
	_bed.set_shader_parameter("phase", seconds)
	_sun.rotation_degrees = Vector3(-6.1 - 1.8 * sin(seconds * 0.14), 172.0 + 6.0 * sin(seconds * 0.12), 0)
	for i in _glows.size():
		_glows[i].light_energy = 3.1 + 0.46 * sin(seconds * 2.3 + i) + 0.25 * sin(seconds * 5.1 + i * 3.1)
