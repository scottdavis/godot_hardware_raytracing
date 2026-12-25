extends SceneTree

const AO = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")

const GRAZING_CAMERA_POS := Vector3(0.0, 1.0, 4.0)
const STEEP_CAMERA_POS := Vector3(0.0, 2.2, 3.4)
const MOVED_X := 3.2


func _initialize() -> void:
	run.call_deferred()


func sample_patch(frames: int = 12) -> Color:
	for i: int in frames:
		await RenderingServer.frame_post_draw
	var image: Image = root.get_texture().get_image()
	var center: Vector2i = image.get_size() / 2
	var total := Color(0.0, 0.0, 0.0, 0.0)
	for y: int in range(-12, 13):
		for x: int in range(-12, 13):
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


func fail(message: String) -> void:
	push_error(message)
	quit(1)


func run() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var world := Node3D.new()
	root.add_child(world)

	var camera := Camera3D.new()
	camera.fov = 75.0
	camera.cull_mask = 1
	world.add_child(camera)
	camera.look_at_from_position(GRAZING_CAMERA_POS, Vector3.ZERO)

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.BLACK
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.18, 0.18, 0.18)
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	camera.environment = env

	var floor_node: MeshInstance3D = slab(world, Vector3(16.0, 0.2, 16.0), Vector3(0.0, -0.1, 0.0))
	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_color = Color(0.3, 0.3, 0.3)
	floor_mat.metallic = 0.0
	floor_mat.roughness = 0.05
	floor_node.material_override = floor_mat

	# Front face sits at z = -2.5 (2.0..3.1 m from the sampled floor patch) and
	# remains directly visible in the upper viewport for depth-validated color reads.
	var emitter: MeshInstance3D = slab(world, Vector3(2.8, 2.3, 0.2), Vector3(0.0, 1.3, -2.6))
	var emitter_mat := StandardMaterial3D.new()
	emitter_mat.albedo_color = Color.BLACK
	emitter_mat.emission_enabled = true
	emitter_mat.emission = Color.RED
	emitter_mat.emission_energy_multiplier = 2.0
	emitter.material_override = emitter_mat

	var effect: AO = AO.new()
	effect.scene_root = world
	effect.half_resolution = "--half" in args
	effect.strength = 0.0
	effect.gi_strength = 0.0
	effect.sun = null
	effect.sun_strength = 0.0
	effect.reflection_strength = 0.0
	effect.reflection_distance = 12.0
	effect.reflection_max_roughness = 0.45
	camera.add_child(effect)

	if not effect.is_supported():
		print("SKIP no hardware ray queries")
		quit(2 if "--require-rt" in args else 0)
		return

	var baseline: Color = await sample_patch()

	effect.reflection_strength = 1.0
	var red: Color = await sample_patch()

	emitter_mat.emission = Color.BLUE
	var blue: Color = await sample_patch()

	effect.reflection_strength = 0.35
	var partial: Color = await sample_patch()

	effect.reflection_strength = 0.0
	var toggled_off: Color = await sample_patch()

	effect.reflection_strength = 1.0
	effect.active = false
	var inactive: Color = await sample_patch()

	effect.active = true
	effect.strength = 0.5
	effect.reflection_strength = 0.0
	var ao_only: Color = await sample_patch()
	effect.reflection_strength = 1.0
	var combined: Color = await sample_patch()
	emitter_mat.emission = Color.RED
	var combined_red: Color = await sample_patch()
	emitter_mat.emission = Color.BLUE
	# AO also shades the emitter, so compare each color against AO alone.
	if combined.b - ao_only.b < 0.08 or combined_red.r - ao_only.r < 0.08 \
			or combined_red.b > ao_only.b + 0.03 or combined.r > ao_only.r + 0.03:
		fail("Reflection color missing or stale with AO enabled")
		return

	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 6.0
	var ortho: Color = await sample_patch()
	if ortho.b - baseline.b < 0.08:
		fail("Orthographic reflection missing")
		return
	camera.projection = Camera3D.PROJECTION_PERSPECTIVE

	effect.strength = 0.0
	camera.look_at_from_position(STEEP_CAMERA_POS, Vector3.ZERO)
	var steep: Color = await sample_patch()
	camera.look_at_from_position(GRAZING_CAMERA_POS, Vector3.ZERO)

	floor_mat.roughness = 0.85
	var rough_floor: Color = await sample_patch()

	floor_mat.roughness = 0.2
	effect.reflection_max_roughness = 0.5
	var under_max_roughness: Color = await sample_patch()
	effect.reflection_max_roughness = 0.1
	var over_max_roughness: Color = await sample_patch()

	floor_mat.roughness = 0.05
	effect.reflection_max_roughness = 0.45

	effect.reflection_distance = 1.0
	var short_ray: Color = await sample_patch()
	effect.reflection_distance = 12.0
	var long_ray: Color = await sample_patch()

	# A camera-excluded opaque blocker is still in the hardware TLAS.
	# The emitter stays visible in scene color, so closest-hit + depth validation
	# must reject the occluded emitter instead of leaking its color.
	var blocker: MeshInstance3D = slab(world, Vector3(3.2, 1.6, 0.1), Vector3(0.0, 0.8, -1.4))
	blocker.layers = 2
	var blocked: Color = await sample_patch()
	blocker.visible = false
	var restored: Color = await sample_patch()

	emitter.position.x = MOVED_X
	var emitter_moved_away: Color = await sample_patch()
	camera.look_at_from_position(Vector3(MOVED_X, 1.0, 4.0), Vector3(MOVED_X, 0.0, 0.0))
	var camera_followed: Color = await sample_patch()

	emitter.visible = false
	var hidden: Color = await sample_patch()

	print(
		"Reflections baseline, red, blue, partial, steep, toggled_off, inactive, ao_only ",
		[baseline, red, blue, partial, steep, toggled_off, inactive, ao_only]
	)
	print(
		"Reflections rough, under_max, over_max, short, long, blocked, restored, moved, followed, hidden ",
		[rough_floor, under_max_roughness, over_max_roughness, short_ray, long_ray, blocked, restored, emitter_moved_away, camera_followed, hidden]
	)

	if red.r - baseline.r < 0.08 or red.g - baseline.g > 0.03 or red.b - baseline.b > 0.03:
		fail("Expected red reflection on polished floor with AO, GI, and sun off")
		return
	if blue.b - baseline.b < 0.08 or blue.r - baseline.r > 0.03 or blue.g - baseline.g > 0.03:
		fail("Reflection did not update when emitter color changed to blue")
		return
	if partial.b - baseline.b < 0.03 or blue.b - partial.b < 0.03:
		fail("reflection_strength did not scale reflection intensity between 0 and 1")
		return
	if absf(toggled_off.b - baseline.b) > 0.02 or absf(inactive.b - baseline.b) > 0.02:
		fail("Disabling reflection_strength or active did not clear reflections")
		return
	if absf(ao_only.b - baseline.b) > 0.02:
		fail("Reflection persisted when reflection_strength was zero with AO active")
		return
	if steep.b - baseline.b < 0.02 or blue.b - steep.b < 0.04:
		fail("Fresnel weighting did not strengthen grazing reflection over steep viewing angle")
		return
	if absf(rough_floor.b - baseline.b) > 0.02:
		fail("High floor roughness did not suppress reflection")
		return
	if under_max_roughness.b - baseline.b < 0.05 or absf(over_max_roughness.b - baseline.b) > 0.02:
		fail("reflection_max_roughness did not gate glossy floor reflection")
		return
	if absf(short_ray.b - baseline.b) > 0.02 or long_ray.b - baseline.b < 0.08:
		fail("reflection_distance did not gate reflection hit distance")
		return
	if absf(blocked.b - baseline.b) > 0.03 or restored.b - baseline.b < 0.08:
		fail("Hidden-from-camera TLAS blocker did not occlude reflection or failed depth validation")
		return
	if absf(emitter_moved_away.b - baseline.b) > 0.02 or camera_followed.b - baseline.b < 0.08:
		fail("Moving emitter or camera did not update reflected surface")
		return
	if absf(hidden.b - baseline.b) > 0.02:
		fail("Hiding emitter left stale reflection behind")
		return

	effect.queue_free()
	for i in 4:
		await RenderingServer.frame_post_draw
	if camera.compositor != null:
		fail("Removing reflections left the compositor attached")
		return
	print("PASS reflections, Fresnel, toggle, roughness/distance gating, depth validation and movement")
	quit()
