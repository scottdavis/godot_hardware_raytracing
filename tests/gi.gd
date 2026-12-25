extends SceneTree

const AO = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")

func _initialize() -> void:
	for level in [2, 4, 8]:
		if "--msaa=%d" % level in OS.get_cmdline_user_args():
			root.msaa_3d = {2: Viewport.MSAA_2X, 4: Viewport.MSAA_4X, 8: Viewport.MSAA_8X}[level]
	run.call_deferred()

func sample_patch() -> Color:
	for i in 12:
		await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	var center := image.get_size() / 2
	var total := Color(0, 0, 0, 0)
	for y in range(-12, 13):
		for x in range(-12, 13):
			total += image.get_pixel(center.x + x, center.y + y)
	return total / 625.0

func slab(parent: Node3D, size: Vector3, pos: Vector3) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	node.mesh = mesh
	node.position = pos
	parent.add_child(node)
	return node

func run() -> void:
	var world := Node3D.new()
	root.add_child(world)
	var camera := Camera3D.new()
	world.add_child(camera)
	camera.look_at_from_position(Vector3(0, 3, 5), Vector3.ZERO)
	var env := Environment.new()
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.18, 0.18, 0.18)
	camera.environment = env
	slab(world, Vector3(6, 6, 0.2), Vector3(0, 0, -0.1))
	var emitter := slab(world, Vector3(4, 0.1, 2), Vector3(0, -0.65, 1))
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color.BLACK
	mat.emission_enabled = true
	mat.emission = Color.RED
	mat.emission_energy_multiplier = 3.0
	emitter.material_override = mat
	var effect := AO.new()
	effect.scene_root = world
	effect.half_resolution = "--half" in OS.get_cmdline_user_args()
	effect.strength = 0.0
	effect.gi_samples = 8
	camera.add_child(effect)
	if not effect.is_supported():
		print("SKIP no hardware ray queries")
		quit(2 if "--require-rt" in OS.get_cmdline_user_args() else 0)
		return
	var baseline := await sample_patch()
	effect.gi_strength = 1.0
	var red := await sample_patch()
	mat.emission = Color.BLUE
	var blue := await sample_patch()
	effect.gi_distance = 0.25
	var short_ray := await sample_patch()
	effect.gi_distance = 6.0
	# A camera-excluded opaque blocker is still in the hardware TLAS.
	# The emitter stays visible in scene color but cannot light the wall.
	var blocker := slab(world, Vector3(4, 0.05, 2), Vector3(0, -0.3, 1))
	blocker.layers = 2
	camera.cull_mask = 1
	var blocked := await sample_patch()
	blocker.visible = false
	var restored := await sample_patch()
	effect.strength = 0.01
	effect.gi_strength = 0.0
	var disabled := await sample_patch()
	effect.gi_strength = 1.0
	effect.strength = 0.0
	emitter.visible = false
	var hidden := await sample_patch()
	print("GI baseline, red, blue, limited, blocked, restored, hidden ", [baseline, red, blue, short_ray, blocked, restored, hidden])
	if red.r - baseline.r < 0.08 or red.b - baseline.b > 0.03 or blue.b - baseline.b < 0.08 or blue.r - baseline.r > 0.04 or absf(short_ray.b - baseline.b) > 0.02 or absf(hidden.b - baseline.b) > 0.02:
		push_error("Unexpected indirect color transfer")
		quit(1)
		return
	if absf(disabled.b - baseline.b) > 0.02:
		push_error("GI history persisted when AO remained active")
		quit(1)
		return
	if absf(blocked.b - baseline.b) > 0.03 or restored.b - baseline.b < 0.08:
		push_error("Hidden-from-camera blocker did not occlude bounce rays")
		quit(1)
		return
	print("PASS hardware bounce, emission changes, ray distance and removal")
	quit()
