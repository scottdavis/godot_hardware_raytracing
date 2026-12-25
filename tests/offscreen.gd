extends SceneTree

const AO = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")

const CAMERA_POS := Vector3(0.0, 0.0, 3.0)
const MIRROR_POS := Vector3(0.0, 0.0, -0.1)
const EMITTER_POS := Vector3(0.0, 0.0, 5.0)
const BLOCKER_POS := Vector3(0.0, 0.0, 4.0)
const LEFT_MIRROR_POINT := Vector3(-0.9, 0.0, 0.0)
const RIGHT_MIRROR_POINT := Vector3(0.9, 0.0, 0.0)
const LEFT_PANEL_POS := Vector3(-2.4, 0.0, 5.0)
const RIGHT_PANEL_POS := Vector3(2.4, 0.0, 5.0)


func _initialize() -> void:
	for level in [2, 4, 8]:
		if "--msaa=%d" % level in OS.get_cmdline_user_args():
			root.msaa_3d = {2: Viewport.MSAA_2X, 4: Viewport.MSAA_4X, 8: Viewport.MSAA_8X}[level]
	run.call_deferred()


func capture_image(frames: int = 12) -> Image:
	for i: int in frames:
		await RenderingServer.frame_post_draw
	return root.get_texture().get_image()


func patch_from_image(image: Image, uv: Vector2 = Vector2(0.5, 0.5)) -> Color:
	var size: Vector2i = image.get_size()
	var cx: int = clampi(int(roundf(uv.x * float(size.x))), 12, size.x - 13)
	var cy: int = clampi(int(roundf(uv.y * float(size.y))), 12, size.y - 13)
	var total := Color(0.0, 0.0, 0.0, 0.0)
	for y: int in range(-12, 13):
		for x: int in range(-12, 13):
			total += image.get_pixel(cx + x, cy + y)
	return total / 625.0


func sample_patch(frames: int = 12, uv: Vector2 = Vector2(0.5, 0.5)) -> Color:
	var image: Image = await capture_image(frames)
	return patch_from_image(image, uv)


func world_to_uv(camera: Camera3D, world_pos: Vector3) -> Vector2:
	var viewport_size: Vector2 = root.get_visible_rect().size
	return camera.unproject_position(world_pos) / viewport_size


func is_entirely_behind_camera(camera: Camera3D, node: MeshInstance3D) -> bool:
	var aabb: AABB = node.get_aabb()
	var xf: Transform3D = node.global_transform
	for i: int in 8:
		var corner: Vector3 = xf * aabb.get_endpoint(i)
		if not camera.is_position_behind(corner) or camera.is_position_in_frustum(corner):
			return false
	return true


func slab(parent: Node3D, size: Vector3, pos: Vector3) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	node.mesh = mesh
	node.position = pos
	parent.add_child(node)
	return node


func make_emissive_material(color: Color, energy: float = 4.0) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color.BLACK
	mat.emission_enabled = true
	mat.emission = color
	mat.emission_energy_multiplier = energy
	return mat


func near_color(a: Color, b: Color, tol: float = 0.02) -> bool:
	return absf(a.r - b.r) <= tol and absf(a.g - b.g) <= tol and absf(a.b - b.b) <= tol


func is_red_reflection(sample: Color, base: Color) -> bool:
	return sample.r - base.r >= 0.08 and sample.g - base.g <= 0.03 and sample.b - base.b <= 0.03


func is_green_reflection(sample: Color, base: Color) -> bool:
	return sample.g - base.g >= 0.08 and sample.r - base.r <= 0.03 and sample.b - base.b <= 0.03


func is_blue_reflection(sample: Color, base: Color) -> bool:
	return sample.b - base.b >= 0.08 and sample.r - base.r <= 0.03 and sample.g - base.g <= 0.03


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
	camera.look_at_from_position(CAMERA_POS, Vector3.ZERO)

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.BLACK
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.18, 0.18, 0.18)
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	camera.environment = env

	# Vertical polished mirror with front face at z = 0 facing +Z toward camera at z = 3.
	var mirror: MeshInstance3D = slab(world, Vector3(8.0, 6.0, 0.2), MIRROR_POS)
	var mirror_mat := StandardMaterial3D.new()
	mirror_mat.albedo_color = Color(0.05, 0.05, 0.05)
	mirror_mat.metallic = 0.0
	mirror_mat.roughness = 0.05
	mirror.material_override = mirror_mat

	# Real emitter positioned completely behind the camera at z = 5 (front face z = 4.9).
	var emitter: MeshInstance3D = slab(world, Vector3(6.0, 4.0, 0.2), EMITTER_POS)
	var emitter_mat: StandardMaterial3D = make_emissive_material(Color.RED, 4.0)
	emitter.material_override = emitter_mat

	var effect: AO = AO.new()
	var default_offscreen: bool = effect.offscreen_reflections
	if not default_offscreen:
		fail("Expected RayTracedAO.offscreen_reflections to default to true")
		return

	effect.scene_root = world
	effect.half_resolution = "--half" in args
	# Only a lighting pass activates the half-resolution scratch path.
	effect.strength = 0.5 if effect.half_resolution else 0.0
	effect.temporal = false
	effect.gi_strength = 0.0
	effect.sun = null
	effect.sun_strength = 0.0
	effect.reflection_strength = 0.0
	effect.reflection_distance = 16.0
	effect.reflection_max_roughness = 0.45
	camera.add_child(effect)

	if not effect.is_supported():
		print("SKIP no hardware ray queries")
		quit(2 if "--require-rt" in args else 0)
		return

	var baseline_img: Image = await capture_image()
	var left_uv: Vector2 = world_to_uv(camera, LEFT_MIRROR_POINT)
	var right_uv: Vector2 = world_to_uv(camera, RIGHT_MIRROR_POINT)
	var baseline: Color = patch_from_image(baseline_img)
	var baseline_left: Color = patch_from_image(baseline_img, left_uv)
	var baseline_right: Color = patch_from_image(baseline_img, right_uv)

	if not is_entirely_behind_camera(camera, emitter):
		fail("Test setup invalid: offscreen emitter is not completely outside camera frustum")
		return

	# 1. Offscreen reflection reflects emitter behind camera; disabling offscreen_reflections clears it.
	effect.reflection_strength = 1.0
	var red_offscreen: Color = await sample_patch()
	var initial_msaa := root.msaa_3d
	for level in [Viewport.MSAA_2X, Viewport.MSAA_4X, Viewport.MSAA_8X, Viewport.MSAA_DISABLED, initial_msaa]:
		root.msaa_3d = level
		var switched := await sample_patch()
		if not is_red_reflection(switched, baseline):
			fail("Reflection lost after switching MSAA to %d" % level)
			return

	effect.offscreen_reflections = false
	var fallback_disabled: Color = await sample_patch()

	effect.offscreen_reflections = true
	var fallback_restored: Color = await sample_patch()

	# 2. Changing emission color and verifying linear emission conversion (sRGB 0.5 -> ~0.214 linear).
	emitter_mat.emission = Color(0.5, 0.0, 0.0)
	var half_srgb_red: Color = await sample_patch()

	emitter_mat.emission = Color.BLUE
	var blue_emission: Color = await sample_patch()

	# 3. StandardMaterial3D fallback: albedo * 0.18, albedo * 0.18 + linear emission, no material = black.
	emitter_mat.emission_enabled = false
	emitter_mat.albedo_color = Color(0.0, 1.0, 0.0)
	var albedo_only: Color = await sample_patch()

	emitter_mat.emission_enabled = true
	emitter_mat.emission = Color.RED
	emitter_mat.emission_energy_multiplier = 4.0
	var albedo_plus_emission: Color = await sample_patch()
	effect.offscreen_ambient = 0.0
	var in_darkness := await sample_patch()
	if not near_color(in_darkness, red_offscreen):
		fail("Zero ambient must remove albedo but preserve emission")
		return
	effect.offscreen_ambient = 0.18

	emitter.material_override = null
	var no_material: Color = await sample_patch()

	emitter_mat.albedo_color = Color.BLACK
	emitter.material_override = emitter_mat

	# 4. Offscreen blocker (no material = black) occludes emitter; hiding blocker restores reflection.
	var blocker: MeshInstance3D = slab(world, Vector3(6.0, 4.0, 0.2), BLOCKER_POS)
	if not is_entirely_behind_camera(camera, blocker):
		fail("Test setup invalid: offscreen blocker is not completely outside camera frustum")
		return
	var blocked: Color = await sample_patch()

	# The closest hit can supply an explicit HDR color without a standard material.
	blocker.set_meta(&"rt_reflection_color", Color(0, 0, 4))
	var overridden := await sample_patch()
	blocker.remove_meta(&"rt_reflection_color")
	var cleared := await sample_patch()
	if not near_color(overridden, blue_emission) or not near_color(cleared, baseline):
		fail("Changing the blocker metadata did not update the closest hit")
		return

	blocker.visible = false
	var unblocked: Color = await sample_patch()
	blocker.queue_free()

	# 5. Hiding the emitter clears the offscreen reflection.
	emitter.visible = false
	var hidden: Color = await sample_patch()

	print(
		"Offscreen baseline, red, disabled, restored, half_red, blue ",
		[baseline, red_offscreen, fallback_disabled, fallback_restored, half_srgb_red, blue_emission]
	)
	print(
		"Offscreen albedo_only, albedo_plus_emission, no_material, blocked, unblocked, hidden ",
		[albedo_only, albedo_plus_emission, no_material, blocked, unblocked, hidden]
	)

	if not is_red_reflection(red_offscreen, baseline):
		fail("Expected red offscreen reflection from emitter behind camera")
		return
	if not near_color(fallback_disabled, baseline):
		fail("Disabling offscreen_reflections did not clear offscreen fallback reflection")
		return
	if not is_red_reflection(fallback_restored, baseline):
		fail("Re-enabling offscreen_reflections did not restore offscreen fallback reflection")
		return

	var base_lin: Color = baseline.srgb_to_linear()
	var full_red_lin: float = red_offscreen.srgb_to_linear().r - base_lin.r
	var half_red_lin: float = half_srgb_red.srgb_to_linear().r - base_lin.r
	var emission_ratio: float = half_red_lin / maxf(full_red_lin, 1e-6)
	if half_srgb_red.r - baseline.r < 0.04 or emission_ratio < 0.14 or emission_ratio > 0.32:
		fail("Offscreen fallback emission did not scale linearly from sRGB (ratio = %f)" % emission_ratio)
		return

	if not is_blue_reflection(blue_emission, baseline):
		fail("Offscreen reflection did not update when emitter emission changed to blue")
		return

	var albedo_lin: float = albedo_only.srgb_to_linear().g - base_lin.g
	var albedo_ratio: float = albedo_lin / maxf(full_red_lin, 1e-6)
	if albedo_only.g - baseline.g < 0.03 or absf(albedo_only.r - baseline.r) > 0.02 \
			or absf(albedo_only.b - baseline.b) > 0.02 or albedo_ratio < 0.025 or albedo_ratio > 0.075:
		fail("StandardMaterial3D albedo*0.18 fallback mismatch (albedo_only = %s, ratio = %f)" % [albedo_only, albedo_ratio])
		return

	if albedo_plus_emission.r - baseline.r < 0.08 or albedo_plus_emission.g - baseline.g < 0.03 \
			or absf(albedo_plus_emission.g - albedo_only.g) > 0.02 or absf(albedo_plus_emission.b - baseline.b) > 0.02:
		fail("StandardMaterial3D fallback did not combine albedo*0.18 plus linear emission")
		return

	if not near_color(no_material, baseline):
		fail("Offscreen mesh with no material did not fall back to black")
		return

	if not near_color(blocked, baseline) or not is_red_reflection(unblocked, baseline):
		fail("Offscreen blocker did not occlude emitter or failed to restore when hidden")
		return

	if not near_color(hidden, baseline):
		fail("Hiding offscreen emitter left stale reflection behind")
		return

	# 6. Same shared Mesh with different material overrides, tree order, swap, precedence, and sibling hide.
	var shared_mesh := BoxMesh.new()
	shared_mesh.size = Vector3(3.0, 4.0, 0.2)

	var red_mat: StandardMaterial3D = make_emissive_material(Color.RED, 4.0)
	var blue_mat: StandardMaterial3D = make_emissive_material(Color.BLUE, 4.0)
	var green_mat: StandardMaterial3D = make_emissive_material(Color.GREEN, 4.0)

	var left_panel := MeshInstance3D.new()
	left_panel.mesh = shared_mesh
	left_panel.position = LEFT_PANEL_POS
	left_panel.material_override = red_mat
	world.add_child(left_panel)

	var right_panel := MeshInstance3D.new()
	right_panel.mesh = shared_mesh
	right_panel.position = RIGHT_PANEL_POS
	right_panel.material_override = blue_mat
	world.add_child(right_panel)

	if not is_entirely_behind_camera(camera, left_panel) or not is_entirely_behind_camera(camera, right_panel):
		fail("Test setup invalid: shared-mesh panels are not completely outside camera frustum")
		return

	var split_img: Image = await capture_image()
	var left_initial: Color = patch_from_image(split_img, left_uv)
	var right_initial: Color = patch_from_image(split_img, right_uv)

	world.move_child(right_panel, left_panel.get_index())
	var reordered_img: Image = await capture_image()
	var left_reordered: Color = patch_from_image(reordered_img, left_uv)
	var right_reordered: Color = patch_from_image(reordered_img, right_uv)

	left_panel.material_override = blue_mat
	right_panel.material_override = red_mat
	var swapped_img: Image = await capture_image()
	var left_swapped: Color = patch_from_image(swapped_img, left_uv)
	var right_swapped: Color = patch_from_image(swapped_img, right_uv)

	# Precedence order: material_override > surface_override_material > mesh.material > null (black).
	shared_mesh.material = green_mat
	left_panel.set_surface_override_material(0, blue_mat)
	left_panel.material_override = red_mat
	var left_override: Color = await sample_patch(12, left_uv)

	left_panel.material_override = null
	var left_surface_override: Color = await sample_patch(12, left_uv)

	left_panel.set_surface_override_material(0, null)
	var mesh_mat_img: Image = await capture_image()
	var left_mesh_mat: Color = patch_from_image(mesh_mat_img, left_uv)
	var right_still_red: Color = patch_from_image(mesh_mat_img, right_uv)

	shared_mesh.material = null
	var left_cleared_mat: Color = await sample_patch(12, left_uv)

	left_panel.material_override = blue_mat
	left_panel.visible = false
	var sibling_hidden_img: Image = await capture_image()
	var left_hidden: Color = patch_from_image(sibling_hidden_img, left_uv)
	var right_after_hide: Color = patch_from_image(sibling_hidden_img, right_uv)

	print(
		"Offscreen shared mesh initial/reordered/swapped ",
		[left_initial, right_initial, left_reordered, right_reordered, left_swapped, right_swapped]
	)
	print(
		"Offscreen override order & hide ",
		[left_override, left_surface_override, left_mesh_mat, right_still_red, left_cleared_mat, left_hidden, right_after_hide]
	)

	if not is_red_reflection(left_initial, baseline_left) or not is_blue_reflection(right_initial, baseline_right):
		fail("Shared mesh instances did not reflect distinct material overrides")
		return
	if not is_red_reflection(left_reordered, baseline_left) or not is_blue_reflection(right_reordered, baseline_right):
		fail("Reordering shared mesh children scrambled offscreen reflection materials")
		return
	if not is_blue_reflection(left_swapped, baseline_left) or not is_red_reflection(right_swapped, baseline_right):
		fail("Swapping material overrides on shared mesh instances did not update reflections")
		return
	if not is_red_reflection(left_override, baseline_left):
		fail("material_override did not take precedence over surface override and mesh material")
		return
	if not is_blue_reflection(left_surface_override, baseline_left):
		fail("surface_override_material did not take precedence over mesh material")
		return
	if not is_green_reflection(left_mesh_mat, baseline_left) or not is_red_reflection(right_still_red, baseline_right):
		fail("Shared mesh base material fallback failed or overwrote sibling material_override")
		return
	if not near_color(left_cleared_mat, baseline_left):
		fail("Clearing all materials on shared mesh did not fall back to black")
		return
	if not near_color(left_hidden, baseline_left) or not is_red_reflection(right_after_hide, baseline_right):
		fail("Hiding one shared mesh instance corrupted or cleared its sibling reflection")
		return

	effect.queue_free()
	for i: int in 4:
		await RenderingServer.frame_post_draw
	if camera.compositor != null:
		fail("Removing offscreen reflections left the compositor attached")
		return
	print("PASS offscreen reflections, toggle, fallback shading, shared mesh overrides/order, blocker and visibility")
	quit()
