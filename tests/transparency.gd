extends SceneTree

const AO = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")


func _initialize() -> void:
	for level in [2, 4, 8]:
		if "--msaa=%d" % level in OS.get_cmdline_user_args():
			root.msaa_3d = {2: Viewport.MSAA_2X, 4: Viewport.MSAA_4X, 8: Viewport.MSAA_8X}[level]
	run.call_deferred()


func capture_image(frames: int = 10) -> Image:
	for i: int in frames:
		await RenderingServer.frame_post_draw
	return root.get_texture().get_image()


func patch_from_image(image: Image, uv: Vector2 = Vector2(0.5, 0.5), half: int = 10) -> Color:
	var size: Vector2i = image.get_size()
	var cx: int = clampi(int(roundf(uv.x * float(size.x))), half, size.x - half - 1)
	var cy: int = clampi(int(roundf(uv.y * float(size.y))), half, size.y - half - 1)
	var total := Color(0.0, 0.0, 0.0, 0.0)
	var side: int = half * 2 + 1
	for y: int in range(-half, half + 1):
		for x: int in range(-half, half + 1):
			total += image.get_pixel(cx + x, cy + y)
	return total / float(side * side)


func sample_patch(frames: int = 10, uv: Vector2 = Vector2(0.5, 0.5), half: int = 10) -> Color:
	var image: Image = await capture_image(frames)
	return patch_from_image(image, uv, half)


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


func make_opaque_black() -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color.BLACK
	return mat


func make_glass_material(color: Color, alpha: float, trans_mode: BaseMaterial3D.Transparency = BaseMaterial3D.TRANSPARENCY_ALPHA) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.transparency = trans_mode
	mat.albedo_color = Color(color.r, color.g, color.b, alpha)
	mat.roughness = 0.06
	mat.metallic = 0.0
	return mat


func near_color(a: Color, b: Color, tol: float = 0.025) -> bool:
	return absf(a.r - b.r) <= tol and absf(a.g - b.g) <= tol and absf(a.b - b.b) <= tol


func fail(message: String) -> void:
	push_error(message)
	quit(1)


func run() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var half_res: bool = "--half" in args

	# ------------------------------------------------------------------
	# Part 1: Reflection rays through glass/water with opaque behind
	# ------------------------------------------------------------------
	var world := Node3D.new()
	root.add_child(world)

	var camera := Camera3D.new()
	camera.fov = 75.0
	camera.cull_mask = 1
	world.add_child(camera)
	camera.look_at_from_position(Vector3(0.0, 0.0, 3.0), Vector3.ZERO)

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.BLACK
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.18, 0.18, 0.18)
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	camera.environment = env

	var mirror: MeshInstance3D = slab(world, Vector3(8.0, 6.0, 0.2), Vector3(0.0, 0.0, -0.1))
	var mirror_mat := StandardMaterial3D.new()
	mirror_mat.albedo_color = Color(0.05, 0.05, 0.05)
	mirror_mat.roughness = 0.05
	mirror.material_override = mirror_mat

	# Opaque white emitter behind camera at z = 5.0.
	var emitter: MeshInstance3D = slab(world, Vector3(6.0, 4.0, 0.2), Vector3(0.0, 0.0, 5.0))
	emitter.material_override = make_emissive_material(Color.WHITE, 4.0)

	# Pane positioned at z = 3.6 between mirror and emitter.
	var pane: MeshInstance3D = slab(world, Vector3(6.0, 4.0, 0.1), Vector3(0.0, 0.0, 3.6))
	pane.visible = false

	# Secondary opaque blocker behind pane at z = 4.3 (in front of emitter at z = 5.0).
	var behind_blocker: MeshInstance3D = slab(world, Vector3(6.0, 4.0, 0.1), Vector3(0.0, 0.0, 4.3))
	behind_blocker.material_override = make_opaque_black()
	behind_blocker.visible = false

	var effect: AO = AO.new()
	effect.scene_root = world
	effect.half_resolution = half_res
	effect.strength = 0.0
	effect.gi_strength = 0.0
	effect.sun_strength = 0.0
	effect.temporal = false
	effect.reflection_strength = 0.0
	effect.reflection_distance = 16.0
	effect.reflection_max_roughness = 0.45
	effect.offscreen_ambient = 0.0
	camera.add_child(effect)

	if not effect.is_supported():
		print("SKIP no hardware ray queries")
		quit(2 if "--require-rt" in args else 0)
		return

	var baseline: Color = await sample_patch()
	effect.reflection_strength = 1.0
	var unobstructed: Color = await sample_patch()

	pane.visible = true
	pane.material_override = make_opaque_black()
	var opaque_blocked: Color = await sample_patch()

	# Neutral clear glass (TRANSPARENCY_ALPHA) -> partial attenuation between opaque and unobstructed.
	pane.material_override = make_glass_material(Color.WHITE, 0.45, BaseMaterial3D.TRANSPARENCY_ALPHA)
	var neutral_glass: Color = await sample_patch()

	# glTF-style depth-prepass glass (TRANSPARENCY_ALPHA_DEPTH_PRE_PASS) -> same transmissive behavior.
	pane.material_override = make_glass_material(Color.WHITE, 0.45, BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS)
	var prepass_glass: Color = await sample_patch()

	# Cyan tinted glass in front of white emitter -> green/blue strongly exceed red.
	pane.material_override = make_glass_material(Color(0.05, 0.95, 0.95), 0.40, BaseMaterial3D.TRANSPARENCY_ALPHA)
	var cyan_glass: Color = await sample_patch()

	# Opaque blocker BEHIND the glass blocks the emitter completely.
	behind_blocker.visible = true
	var blocked_behind_glass: Color = await sample_patch()
	behind_blocker.visible = false

	# Disabling transparent_rays forces the opaque fast path (glass blocks emitter).
	effect.transparent_rays = false
	var fast_path_opaque: Color = await sample_patch()
	effect.transparent_rays = true
	var restored_cyan: Color = await sample_patch()

	# Alpha-scissor cutout must stay opaque (not transmissive).
	var cutout_mat := make_glass_material(Color.WHITE, 0.35, BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR)
	pane.material_override = cutout_mat
	var cutout_blocked: Color = await sample_patch()

	# Custom ShaderMaterial with explicit rt_transmission_color metadata (water/glass shader path).
	pane.material_override = ShaderMaterial.new()
	pane.set_meta(&"rt_transmission_color", Color(0.15, 0.72, 0.65))
	var water_meta: Color = await sample_patch()
	# Setting Color(0, 0, 0) explicitly forces opaque.
	pane.set_meta(&"rt_transmission_color", Color(0.0, 0.0, 0.0))
	var water_meta_opaque: Color = await sample_patch()
	pane.remove_meta(&"rt_transmission_color")

	# Multi-surface mesh (surface 0 = opaque bottom half, surface 1 = depth-prepass glass top half).
	pane.visible = false
	var multi_mesh := ArrayMesh.new()
	var lower_box := BoxMesh.new()
	lower_box.size = Vector3(6.0, 2.0, 0.1)
	var lower_arrays := lower_box.surface_get_arrays(0)
	var lower_verts: PackedVector3Array = lower_arrays[Mesh.ARRAY_VERTEX]
	for i in lower_verts.size():
		lower_verts[i].y -= 1.0
	lower_arrays[Mesh.ARRAY_VERTEX] = lower_verts
	multi_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, lower_arrays)
	multi_mesh.surface_set_material(0, make_opaque_black())

	var upper_box := BoxMesh.new()
	upper_box.size = Vector3(6.0, 2.0, 0.1)
	var upper_arrays := upper_box.surface_get_arrays(0)
	var upper_verts: PackedVector3Array = upper_arrays[Mesh.ARRAY_VERTEX]
	for i in upper_verts.size():
		upper_verts[i].y += 1.0
	upper_arrays[Mesh.ARRAY_VERTEX] = upper_verts
	multi_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, upper_arrays)
	multi_mesh.surface_set_material(1, make_glass_material(Color(0.1, 0.9, 0.9), 0.35, BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS))

	var multi_node := MeshInstance3D.new()
	multi_node.mesh = multi_mesh
	multi_node.position = Vector3(0.0, 0.0, 3.6)
	world.add_child(multi_node)
	var multi_img: Image = await capture_image()
	var multi_upper_glass: Color = patch_from_image(multi_img, Vector2(0.5, 0.43), 6)
	var multi_lower_opaque: Color = patch_from_image(multi_img, Vector2(0.5, 0.57), 6)
	multi_node.queue_free()

	# MSAA switching preserves transmissive reflections.
	pane.visible = true
	pane.material_override = make_glass_material(Color(0.05, 0.95, 0.95), 0.40, BaseMaterial3D.TRANSPARENCY_ALPHA)
	var initial_msaa := root.msaa_3d
	for level in [Viewport.MSAA_2X, Viewport.MSAA_4X, Viewport.MSAA_DISABLED, initial_msaa]:
		root.msaa_3d = level
		var msaa_sample: Color = await sample_patch()
		if msaa_sample.g - baseline.g < 0.06 or msaa_sample.g <= msaa_sample.r + 0.04:
			fail("Transmissive cyan reflection lost after switching MSAA to %d: %s" % [level, msaa_sample])
			return

	print("Refl baseline/unobstructed/opaque/neutral/prepass/cyan ", [baseline, unobstructed, opaque_blocked, neutral_glass, prepass_glass, cyan_glass])
	print("Refl behind_blk/fast_opaque/cutout/water_meta/multi_up/multi_lo ", [blocked_behind_glass, fast_path_opaque, cutout_blocked, water_meta, multi_upper_glass, multi_lower_opaque])

	if unobstructed.r - baseline.r < 0.15:
		fail("Unobstructed white reflection too weak: %s" % unobstructed)
		return
	if not near_color(opaque_blocked, baseline):
		fail("Opaque pane did not block reflection: %s" % opaque_blocked)
		return
	if neutral_glass.r <= opaque_blocked.r + 0.04 or neutral_glass.r >= unobstructed.r - 0.04:
		fail("Neutral glass did not partially attenuate reflection (opaque=%s glass=%s open=%s)" % [opaque_blocked, neutral_glass, unobstructed])
		return
	if not near_color(prepass_glass, neutral_glass, 0.03):
		fail("ALPHA_DEPTH_PRE_PASS glass did not match ALPHA glass (%s vs %s)" % [prepass_glass, neutral_glass])
		return
	if cyan_glass.g - baseline.g < 0.06 or cyan_glass.b - baseline.b < 0.06 or cyan_glass.g <= cyan_glass.r + 0.04:
		fail("Cyan glass did not tint reflected white emitter: %s" % cyan_glass)
		return
	if not near_color(blocked_behind_glass, baseline):
		fail("Opaque blocker behind glass did not block reflection: %s" % blocked_behind_glass)
		return
	if not near_color(fast_path_opaque, baseline) or not near_color(restored_cyan, cyan_glass, 0.03):
		fail("transparent_rays toggle failed (%s / %s)" % [fast_path_opaque, restored_cyan])
		return
	if not near_color(cutout_blocked, baseline):
		fail("ALPHA_SCISSOR cutout must remain opaque, not transmissive: %s" % cutout_blocked)
		return
	if water_meta.g - baseline.g < 0.06 or water_meta.g <= water_meta.r + 0.04 or not near_color(water_meta_opaque, baseline):
		fail("rt_transmission_color metadata failed (%s / %s)" % [water_meta, water_meta_opaque])
		return
	if multi_upper_glass.g - baseline.g < 0.06 or multi_upper_glass.g <= multi_upper_glass.r + 0.04 or not near_color(multi_lower_opaque, baseline):
		fail("Multi-surface opaque+glass split failed (upper=%s lower=%s)" % [multi_upper_glass, multi_lower_opaque])
		return

	# Clean up Part 1 scene.
	effect.queue_free()
	world.queue_free()
	await capture_image(4)

	# ------------------------------------------------------------------
	# Part 2: Sun shadow & AO rays through glass vs opaque vs unobstructed
	# ------------------------------------------------------------------
	var sun_world := Node3D.new()
	root.add_child(sun_world)
	var ortho_cam := Camera3D.new()
	ortho_cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	ortho_cam.size = 6.0
	ortho_cam.position = Vector3(0.0, 0.0, 5.0)
	ortho_cam.cull_mask = 1
	sun_world.add_child(ortho_cam)
	var sun_env := Environment.new()
	sun_env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	sun_env.ambient_light_color = Color(0.65, 0.65, 0.65)
	sun_env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	ortho_cam.environment = sun_env

	var wall: MeshInstance3D = slab(sun_world, Vector3(8.0, 8.0, 0.2), Vector3(0.0, 0.0, -0.1))
	var wall_mat := StandardMaterial3D.new()
	wall_mat.albedo_color = Color(0.8, 0.8, 0.8)
	wall.material_override = wall_mat

	# Place sun directly along +Z so casters at (0, 0, z) cast straight onto wall center.
	# Keep total wall radiance below 1.0 so partial glass attenuation never clips in SDR.
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = false
	sun.light_energy = 0.1
	sun_world.add_child(sun)

	# Hide casters from camera (layers = 2) so we measure pure RT ray shadow on the wall center!
	var caster: MeshInstance3D = slab(sun_world, Vector3(2.4, 2.4, 0.1), Vector3(0.0, 0.0, 1.0))
	caster.layers = 2
	caster.visible = false

	var far_blocker: MeshInstance3D = slab(sun_world, Vector3(2.4, 2.4, 0.1), Vector3(0.0, 0.0, 2.2))
	far_blocker.layers = 2
	far_blocker.material_override = make_opaque_black()
	far_blocker.visible = false

	var sun_ao: AO = AO.new()
	sun_ao.scene_root = sun_world
	sun_ao.half_resolution = half_res
	sun_ao.temporal = false
	sun_ao.strength = 0.0
	sun_ao.sun = sun
	sun_ao.sun_strength = 0.85
	sun_ao.sun_angle = 0.0
	sun_ao.sun_samples = 1
	ortho_cam.add_child(sun_ao)

	var sun_open: float = (await sample_patch()).get_luminance()
	caster.visible = true
	caster.material_override = make_opaque_black()
	var sun_opaque: float = (await sample_patch()).get_luminance()

	caster.material_override = make_glass_material(Color.WHITE, 0.35, BaseMaterial3D.TRANSPARENCY_ALPHA)
	var sun_glass: float = (await sample_patch()).get_luminance()

	far_blocker.visible = true
	var sun_glass_plus_opaque: float = (await sample_patch()).get_luminance()
	far_blocker.visible = false

	# Now test AO through glass vs opaque vs unobstructed (radius = 2.5, caster at z = 0.4, far_blocker right behind at z = 0.55).
	sun_ao.sun_strength = 0.0
	sun_ao.strength = 1.0
	sun_ao.radius = 2.5
	sun_ao.samples = 16
	caster.position.z = 0.4
	far_blocker.position.z = 0.55

	caster.visible = false
	var ao_open: float = (await sample_patch()).get_luminance()
	caster.visible = true
	caster.material_override = make_opaque_black()
	var ao_opaque: float = (await sample_patch()).get_luminance()
	caster.material_override = make_glass_material(Color.WHITE, 0.35, BaseMaterial3D.TRANSPARENCY_ALPHA)
	var ao_glass: float = (await sample_patch()).get_luminance()
	far_blocker.visible = true
	var ao_glass_plus_opaque: float = (await sample_patch()).get_luminance()

	print("Sun open/opaque/glass/glass+opaque ", [sun_open, sun_opaque, sun_glass, sun_glass_plus_opaque])
	print("AO  open/opaque/glass/glass+opaque ", [ao_open, ao_opaque, ao_glass, ao_glass_plus_opaque])

	if sun_open - sun_opaque < 0.2:
		fail("Sun opaque shadow missing: %s -> %s" % [sun_open, sun_opaque])
		return
	if sun_glass <= sun_opaque + 0.08 or sun_glass >= sun_open - 0.05:
		fail("Sun glass shadow not strictly between opaque and unobstructed: %s" % [[sun_opaque, sun_glass, sun_open]])
		return
	if absf(sun_glass_plus_opaque - sun_opaque) > 0.03:
		fail("Opaque blocker behind glass did not restore full sun shadow: %s vs %s" % [sun_glass_plus_opaque, sun_opaque])
		return
	if ao_open - ao_opaque < 0.1:
		fail("AO opaque darkening missing: %s -> %s" % [ao_open, ao_opaque])
		return
	if ao_glass <= ao_opaque + 0.04 or ao_glass >= ao_open - 0.02:
		fail("AO glass occlusion not strictly between opaque and unobstructed: %s" % [[ao_opaque, ao_glass, ao_open]])
		return
	if ao_glass_plus_opaque >= ao_glass - 0.06:
		fail("Opaque blocker behind glass did not darken AO rays: %s vs glass %s" % [ao_glass_plus_opaque, ao_glass])
		return

	sun_ao.queue_free()
	sun_world.queue_free()
	await capture_image(4)

	# ------------------------------------------------------------------
	# Part 3: Diffuse GI bounce through tinted glass to visible emitter
	# ------------------------------------------------------------------
	var gi_world := Node3D.new()
	root.add_child(gi_world)
	var gi_cam := Camera3D.new()
	gi_cam.cull_mask = 1
	gi_world.add_child(gi_cam)
	gi_cam.look_at_from_position(Vector3(0.0, 3.0, 5.0), Vector3.ZERO)
	var gi_env := Environment.new()
	gi_env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	gi_env.ambient_light_color = Color(0.18, 0.18, 0.18)
	gi_cam.environment = gi_env

	slab(gi_world, Vector3(6.0, 6.0, 0.2), Vector3(0.0, 0.0, -0.1))
	var gi_emitter: MeshInstance3D = slab(gi_world, Vector3(4.0, 0.1, 2.0), Vector3(0.0, -0.65, 1.0))
	gi_emitter.material_override = make_emissive_material(Color.WHITE, 3.0)

	# Camera-excluded pane in the TLAS between wall and emitter.
	var gi_pane: MeshInstance3D = slab(gi_world, Vector3(4.0, 0.05, 2.0), Vector3(0.0, -0.30, 1.0))
	gi_pane.layers = 2
	gi_pane.visible = false

	var gi_behind: MeshInstance3D = slab(gi_world, Vector3(4.0, 0.05, 2.0), Vector3(0.0, -0.45, 1.0))
	gi_behind.layers = 2
	gi_behind.material_override = make_opaque_black()
	gi_behind.visible = false

	var gi_effect: AO = AO.new()
	gi_effect.scene_root = gi_world
	gi_effect.half_resolution = half_res
	gi_effect.strength = 0.0
	gi_effect.temporal = false
	gi_effect.gi_samples = 8
	gi_effect.gi_strength = 0.0
	gi_cam.add_child(gi_effect)

	var gi_base: Color = await sample_patch()
	gi_effect.gi_strength = 1.0
	var gi_open: Color = await sample_patch()

	gi_pane.visible = true
	gi_pane.material_override = make_opaque_black()
	var gi_opaque: Color = await sample_patch()

	gi_pane.material_override = ShaderMaterial.new()
	gi_pane.set_meta(&"rt_transmission_color", Color(0.05, 0.10, 0.90))
	var gi_blue_glass: Color = await sample_patch()

	gi_behind.visible = true
	var gi_blocked_behind: Color = await sample_patch()

	print("GI base/open/opaque/blue_glass/behind ", [gi_base, gi_open, gi_opaque, gi_blue_glass, gi_blocked_behind])

	if gi_open.b - gi_base.b < 0.08 or gi_open.r - gi_base.r < 0.08:
		fail("Unobstructed white GI bounce too weak: %s vs %s" % [gi_open, gi_base])
		return
	if absf(gi_opaque.b - gi_base.b) > 0.03:
		fail("Opaque pane did not block GI bounce: %s vs %s" % [gi_opaque, gi_base])
		return
	if gi_blue_glass.b - gi_base.b < 0.05 or gi_blue_glass.b <= gi_blue_glass.r + 0.03:
		fail("Blue tinted glass did not transmit blue GI bounce: %s" % gi_blue_glass)
		return
	if absf(gi_blocked_behind.b - gi_base.b) > 0.03:
		fail("Opaque blocker behind glass did not block GI bounce: %s vs %s" % [gi_blocked_behind, gi_base])
		return

	gi_effect.queue_free()
	gi_world.queue_free()
	await capture_image(4)
	print("PASS ray-traced transparency (reflections, sun, AO, GI, tint, multi-surface, opaque blocker, MSAA)")
	quit()
