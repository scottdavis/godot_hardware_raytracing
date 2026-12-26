extends SceneTree

const AO = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")


class ShiftLimbModifier extends SkeletonModifier3D:
	var target_bone := 1
	var world_offset := Vector3(4.0, 0.0, 0.0)

	func _process_modification() -> void:
		var skel := get_skeleton()
		if skel == null or target_bone < 0 or target_bone >= skel.get_bone_count():
			return
		var g := skel.get_bone_global_pose(target_bone)
		g.origin += world_offset
		skel.set_bone_global_pose(target_bone, g)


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


func make_solid_texture(color: Color, dim: int = 16) -> ImageTexture:
	var img := Image.create(dim, dim, false, Image.FORMAT_RGBA8)
	img.fill(color)
	return ImageTexture.create_from_image(img)


# Builds a rigged 2-bone Skeleton3D + skinned BoxMesh bound 100% to bone 1.
# At rest pose, bone 1 sits at `rest_offset`; moving bone 1 shifts the skinned box live.
func make_skinned_actor(parent: Node3D, box_size: Vector3, rest_offset: Vector3, mat: Material) -> Dictionary:
	var skel := Skeleton3D.new()
	parent.add_child(skel)
	var root_idx := skel.add_bone("root")
	skel.set_bone_rest(root_idx, Transform3D.IDENTITY)
	var limb_idx := skel.add_bone("limb")
	skel.set_bone_parent(limb_idx, root_idx)
	skel.set_bone_rest(limb_idx, Transform3D(Basis.IDENTITY, rest_offset))
	skel.reset_bone_poses()

	var box := BoxMesh.new()
	box.size = box_size
	var src_arrays := box.surface_get_arrays(0)
	var verts: PackedVector3Array = src_arrays[Mesh.ARRAY_VERTEX]
	for i in verts.size():
		verts[i] += rest_offset
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	bones.resize(verts.size() * 4)
	weights.resize(verts.size() * 4)
	for i in verts.size():
		bones[i * 4 + 0] = 1
		bones[i * 4 + 1] = 0
		bones[i * 4 + 2] = 0
		bones[i * 4 + 3] = 0
		weights[i * 4 + 0] = 1.0
		weights[i * 4 + 1] = 0.0
		weights[i * 4 + 2] = 0.0
		weights[i * 4 + 3] = 0.0

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = src_arrays[Mesh.ARRAY_NORMAL]
	arrays[Mesh.ARRAY_TEX_UV] = src_arrays[Mesh.ARRAY_TEX_UV]
	arrays[Mesh.ARRAY_INDEX] = src_arrays[Mesh.ARRAY_INDEX]
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights

	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)

	var skin := Skin.new()
	skin.add_named_bind("root", Transform3D.IDENTITY)
	skin.add_named_bind("limb", Transform3D(Basis.IDENTITY, -rest_offset))

	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.skin = skin
	mi.skeleton = NodePath("..")
	mi.material_override = mat
	skel.add_child(mi)
	return {"skeleton": skel, "mesh": mi, "limb_idx": limb_idx}


func near_color(a: Color, b: Color, tol: float = 0.025) -> bool:
	return absf(a.r - b.r) <= tol and absf(a.g - b.g) <= tol and absf(a.b - b.b) <= tol


func fail(message: String) -> void:
	push_error(message)
	quit(1)


func run() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var half_res: bool = "--half" in args

	# ------------------------------------------------------------------
	# Part 0: Blend shape modes (RELATIVE vs NORMALIZED), bounded skinned rest
	#         cache under crowd churn, mesh/skin edit invalidation, and texture bounds
	# (Runs in BOTH default and separate render-thread modes!)
	# ------------------------------------------------------------------
	var reg_rt := RtGeometry.new()
	if not reg_rt.call(&"supports_skinned_proxies"):
		fail("RtGeometry.supports_skinned_proxies() must return true")
		return

	# 0a. ArrayMesh blend_shape_mode: NORMALIZED vs RELATIVE
	for mode_idx in [Mesh.BLEND_SHAPE_MODE_NORMALIZED, Mesh.BLEND_SHAPE_MODE_RELATIVE]:
		var bs_root := Node3D.new()
		root.add_child(bs_root)
		var bs_skel := Skeleton3D.new()
		bs_root.add_child(bs_skel)
		var b0 := bs_skel.add_bone("root")
		bs_skel.set_bone_rest(b0, Transform3D.IDENTITY)
		bs_skel.reset_bone_poses()

		var box := BoxMesh.new()
		box.size = Vector3(0.4, 0.4, 0.4)
		var base_arr := box.surface_get_arrays(0)
		var base_v: PackedVector3Array = base_arr[Mesh.ARRAY_VERTEX].duplicate()
		var bs_v: PackedVector3Array = base_arr[Mesh.ARRAY_VERTEX].duplicate()
		var bones := PackedInt32Array()
		var weights := PackedFloat32Array()
		bones.resize(base_v.size() * 4)
		weights.resize(base_v.size() * 4)
		for i in base_v.size():
			base_v[i] += Vector3(-1.5, 0.0, 0.0)
			# For NORMALIZED: target vertices sit at x = +1.5.
			# For RELATIVE: delta vertices add (+3.0, 0, 0) to base (-1.5) -> x = +1.5!
			if mode_idx == Mesh.BLEND_SHAPE_MODE_NORMALIZED:
				bs_v[i] = bs_v[i] + Vector3(1.5, 0.0, 0.0)
			else:
				bs_v[i] = Vector3(3.0, 0.0, 0.0)
			bones[i * 4] = 0
			weights[i * 4] = 1.0
		base_arr[Mesh.ARRAY_VERTEX] = base_v
		base_arr[Mesh.ARRAY_BONES] = bones
		base_arr[Mesh.ARRAY_WEIGHTS] = weights
		var shape_arr := []
		shape_arr.resize(Mesh.ARRAY_MAX)
		shape_arr[Mesh.ARRAY_VERTEX] = bs_v
		shape_arr[Mesh.ARRAY_NORMAL] = base_arr[Mesh.ARRAY_NORMAL]

		var am := ArrayMesh.new()
		am.blend_shape_mode = mode_idx
		am.add_blend_shape("shift")
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, base_arr, [shape_arr])
		var skin := Skin.new()
		skin.add_named_bind("root", Transform3D.IDENTITY)
		var mi := MeshInstance3D.new()
		mi.mesh = am
		mi.skin = skin
		mi.skeleton = NodePath("..")
		mi.set_blend_shape_value(0, 1.0)
		bs_skel.add_child(mi)

		var faces: PackedVector3Array = reg_rt.collect_faces(bs_root)
		if faces.is_empty():
			fail("Blend shape mode %d produced empty faces" % mode_idx)
			return
		var sum_x := 0.0
		for v in faces:
			sum_x += v.x
		var mean_x := sum_x / float(faces.size())
		if absf(mean_x - 1.5) > 0.05:
			fail("Blend shape mode %d wrong mean X: got %f expected 1.5" % [mode_idx, mean_x])
			return
		bs_root.free()
	reg_rt.clear_cache()

	# 0b. Crowd churn (8 actors, 4 visible at a time across 20 swaps) + Skin/Mesh edit invalidation
	var churn_root := Node3D.new()
	root.add_child(churn_root)
	var churn_actors: Array[Dictionary] = []
	for idx in 8:
		var act := make_skinned_actor(churn_root, Vector3(0.5, 0.5, 0.5), Vector3(float(idx) * 2.0, 0.0, 0.0), StandardMaterial3D.new())
		(act["mesh"] as MeshInstance3D).visible = false
		churn_actors.append(act)
	for step in 20:
		for idx in 8:
			var active_now := ((idx - step) % 8 + 8) % 8 < 4
			(churn_actors[idx]["mesh"] as MeshInstance3D).visible = active_now
		var _f: RefCounted = reg_rt.call(&"snapshot", churn_root)
	var churn_stats: PackedInt64Array = reg_rt.call(&"skinning_stats")
	# [rest_extractions, rest_cache_hits, bind_rebuilds, pose_rebuilds, pose_cache_hits]
	print("Crowd churn stats (8 rigs, 20 nearest-4 rotations): ", churn_stats)
	if churn_stats[0] != 8:
		fail("Expected exactly 8 rest-mesh extractions across 20 crowd churn swaps, got %s" % [churn_stats])
		return
	if churn_stats[1] < 70:
		fail("Expected >= 70 rest-mesh cache hits across 20 crowd churn swaps, got %s" % [churn_stats])
		return
	if churn_stats[2] != 8:
		fail("Expected exactly 8 bind-map builds across 20 crowd churn swaps, got %s" % [churn_stats])
		return

	# In-place Skin bind-pose edit must invalidate bind & pose cache immediately.
	for idx in 8:
		(churn_actors[idx]["mesh"] as MeshInstance3D).visible = (idx == 0)
	var act0_mi: MeshInstance3D = churn_actors[0]["mesh"]
	var act0_skin: Skin = act0_mi.skin
	var f_before_bind: PackedVector3Array = reg_rt.collect_faces(churn_root)
	var mean_before := 0.0
	for v in f_before_bind:
		mean_before += v.x
	mean_before /= float(f_before_bind.size())
	act0_skin.set_bind_pose(1, Transform3D(Basis.IDENTITY, Vector3(5.0, 0.0, 0.0)))
	var f_after_bind: PackedVector3Array = reg_rt.collect_faces(churn_root)
	var mean_after_bind := 0.0
	for v in f_after_bind:
		mean_after_bind += v.x
	mean_after_bind /= float(f_after_bind.size())
	var stats_bind: PackedInt64Array = reg_rt.call(&"skinning_stats")
	if absf((mean_after_bind - mean_before) - 5.0) > 0.05 or stats_bind[2] != churn_stats[2] + 1:
		fail("In-place Skin.set_bind_pose did not invalidate bind/pose cache: before=%f after=%f stats=%s" % [mean_before, mean_after_bind, stats_bind])
		return

	# In-place skinned ArrayMesh edit must invalidate rest & pose cache immediately.
	var act0_am := act0_mi.mesh as ArrayMesh
	var edited_arr := act0_am.surface_get_arrays(0)
	var edited_verts: PackedVector3Array = edited_arr[Mesh.ARRAY_VERTEX].duplicate()
	for i in edited_verts.size():
		edited_verts[i].x += 3.0
	edited_arr[Mesh.ARRAY_VERTEX] = edited_verts
	act0_am.clear_surfaces()
	act0_am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, edited_arr)
	var f_after_mesh: PackedVector3Array = reg_rt.collect_faces(churn_root)
	var mean_after_mesh := 0.0
	for v in f_after_mesh:
		mean_after_mesh += v.x
	mean_after_mesh /= float(f_after_mesh.size())
	var stats_mesh: PackedInt64Array = reg_rt.call(&"skinning_stats")
	if absf((mean_after_mesh - mean_after_bind) - 3.0) > 0.05 or stats_mesh[0] != stats_bind[0] + 1:
		fail("In-place skinned ArrayMesh edit did not invalidate rest/pose cache: before=%f after=%f stats=%s" % [mean_after_bind, mean_after_mesh, stats_mesh])
		return
	churn_root.free()

	# 0c. ImageTexture readback size bound + ImageTexture.changed invalidation
	var big_img := Image.create(512, 512, false, Image.FORMAT_RGBA8)
	big_img.fill(Color.RED)
	var big_tex := ImageTexture.create_from_image(big_img)
	var big_sample: Color = reg_rt.call(&"sample_texture_linear", big_tex)
	if big_sample.a != 0.0:
		fail("Oversized 512x512 ImageTexture should skip GPU readback, got %s" % big_sample)
		return
	var mut_img := Image.create(16, 16, false, Image.FORMAT_RGBA8)
	mut_img.fill(Color(0.9, 0.1, 0.1, 1.0))
	var mut_tex := ImageTexture.create_from_image(mut_img)
	var s_red: Color = reg_rt.call(&"sample_texture_linear", mut_tex)
	mut_img.fill(Color(0.1, 0.9, 0.1, 1.0))
	mut_tex.set_image(mut_img)
	var s_green: Color = reg_rt.call(&"sample_texture_linear", mut_tex)
	if s_red.r <= s_red.g + 0.3 or s_green.g <= s_green.r + 0.3:
		fail("ImageTexture.set_image did not invalidate TextureCache: red=%s green=%s" % [s_red, s_green])
		return
	reg_rt.clear_cache()
	print("PASS Part 0: blend shape modes (NORMALIZED/RELATIVE), crowd churn rest cache, skin/mesh edit invalidation, texture bounds")

	# ------------------------------------------------------------------
	# Part 1: Direct CPU skinning + in-place BLAS reuse (zero churn, no rest-pose ghost)
	# (Local RenderingDevice trace_depth only runs when main thread == render thread.)
	# ------------------------------------------------------------------
	if RenderingServer.is_on_render_thread():
		var probe_root := Node3D.new()
		root.add_child(probe_root)
		var red_emissive := StandardMaterial3D.new()
		red_emissive.albedo_color = Color.BLACK
		red_emissive.emission_enabled = true
		red_emissive.emission = Color.RED
		red_emissive.emission_energy_multiplier = 4.0

		var probe_actor := make_skinned_actor(probe_root, Vector3(1.2, 1.2, 0.4), Vector3(-1.5, 0.0, 0.0), red_emissive)
		var probe_skel: Skeleton3D = probe_actor["skeleton"]
		var probe_mi: MeshInstance3D = probe_actor["mesh"]
		var probe_limb: int = probe_actor["limb_idx"]

		var rt := RtGeometry.new()
		if not rt.is_supported():
			print("SKIP no hardware ray queries")
			quit(2 if "--require-rt" in args else 0)
			return

		var d0: PackedFloat32Array = rt.trace_depth(probe_root, Vector3(0.0, 0.0, 4.0), 6.0, 64)
		var stats0: PackedInt64Array = rt.cache_stats()
		# x = -1.5 maps to pixel x = 16, x = +1.5 maps to pixel x = 48 in span=6, size=64.
		var hit_left_rest: float = d0[32 * 64 + 16]
		var hit_right_rest: float = d0[32 * 64 + 48]
		if hit_left_rest < 3.5 or hit_left_rest > 4.2 or hit_right_rest != -1.0:
			fail("Rest-pose skinned depth mismatch: left=%f right=%f" % [hit_left_rest, hit_right_rest])
			return

		# Animate bone 1 across 5 poses ending at x = +1.5. BLAS allocation count must remain 1!
		for step in range(1, 6):
			var tx := lerpf(-1.5, 1.5, float(step) / 5.0)
			probe_skel.set_bone_pose_position(probe_limb, Vector3(tx, 0.0, 0.0))
			var ds: PackedFloat32Array = rt.trace_depth(probe_root, Vector3(0.0, 0.0, 4.0), 6.0, 64)
			if step == 5:
				var hit_left_posed: float = ds[32 * 64 + 16]
				var hit_right_posed: float = ds[32 * 64 + 48]
				if hit_left_posed != -1.0 or hit_right_posed < 3.5 or hit_right_posed > 4.2:
					fail("Posed skinned mesh left rest-pose ghost or missed new pose: left=%f right=%f" % [hit_left_posed, hit_right_posed])
					return
		var stats_after: PackedInt64Array = rt.cache_stats()
		if stats_after[1] != stats0[1]:
			fail("Dynamic skinned BLAS churned allocations during animation: before=%s after=%s" % [stats0, stats_after])
			return

		# Broken skeleton path must NOT fall back to rest-pose geometry.
		probe_mi.skeleton = NodePath("")
		var d_broken: PackedFloat32Array = rt.trace_depth(probe_root, Vector3(0.0, 0.0, 4.0), 6.0, 64)
		if d_broken[32 * 64 + 16] != -1.0 or d_broken[32 * 64 + 48] != -1.0:
			fail("Detached skeleton fell back to rest-pose ghost")
			return

		rt.clear_cache()
		probe_root.queue_free()
		await capture_image(2)
		print("PASS Part 1: live CPU skinning, zero rest-pose ghost, zero BLAS churn ", stats_after)

	# ------------------------------------------------------------------
	# Part 2: Animated reflection silhouette, offscreen textured color, visible/hidden,
	#         opaque occlusion, and zero AO self-occlusion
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
	env.ambient_light_color = Color(0.22, 0.22, 0.22)
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	camera.environment = env

	# Polished silver mirror so both frontal dielectric and animated silhouettes read cleanly.
	var mirror: MeshInstance3D = slab(world, Vector3(9.0, 6.0, 0.2), Vector3(0.0, 0.0, -0.1))
	var mirror_mat := StandardMaterial3D.new()
	mirror_mat.albedo_color = Color(0.92, 0.92, 0.92)
	mirror_mat.metallic = 1.0
	mirror_mat.roughness = 0.05
	mirror.material_override = mirror_mat

	# Place animated skinned character completely BEHIND camera at z = 5.0 (100% offscreen!),
	# textured with a bright warm orange-red ImageTexture (albedo_color = WHITE).
	var char_mat := StandardMaterial3D.new()
	char_mat.albedo_color = Color.WHITE
	char_mat.albedo_texture = make_solid_texture(Color(0.95, 0.28, 0.08))
	char_mat.roughness = 0.7

	var actor := make_skinned_actor(world, Vector3(2.2, 2.8, 0.4), Vector3(-2.0, 0.0, 5.0), char_mat)
	var actor_skel: Skeleton3D = actor["skeleton"]
	var actor_mi: MeshInstance3D = actor["mesh"]
	var actor_limb: int = actor["limb_idx"]

	var blocker: MeshInstance3D = slab(world, Vector3(8.0, 5.0, 0.1), Vector3(0.0, 0.0, 3.6))
	var black_mat := StandardMaterial3D.new()
	black_mat.albedo_color = Color.BLACK
	blocker.material_override = black_mat
	blocker.visible = false

	var effect: AO = AO.new()
	effect.scene_root = world
	effect.half_resolution = half_res
	effect.temporal = false
	effect.strength = 0.0
	effect.gi_strength = 0.0
	effect.sun_strength = 0.0
	effect.reflection_strength = 1.0
	effect.reflection_distance = 16.0
	effect.reflection_max_roughness = 0.52
	effect.offscreen_ambient = 0.45
	camera.add_child(effect)

	var left_uv := Vector2(0.32, 0.50)
	var right_uv := Vector2(0.68, 0.50)

	# Baseline with character hidden.
	actor_mi.visible = false
	var img_hidden := await capture_image()
	var base_l := patch_from_image(img_hidden, left_uv)
	var base_r := patch_from_image(img_hidden, right_uv)

	# Visible at rest pose (left side, completely behind camera!).
	actor_mi.visible = true
	var img_rest := await capture_image()
	var rest_l := patch_from_image(img_rest, left_uv)
	var rest_r := patch_from_image(img_rest, right_uv)

	# Pose bone to right side (x = +2.0): reflection must move right with ZERO rest-pose ghost on left!
	actor_skel.set_bone_pose_position(actor_limb, Vector3(2.0, 0.0, 5.0))
	var img_posed := await capture_image()
	var posed_l := patch_from_image(img_posed, left_uv)
	var posed_r := patch_from_image(img_posed, right_uv)

	# Opaque occlusion blocks the posed character reflection.
	blocker.visible = true
	var img_blocked := await capture_image()
	var blocked_r := patch_from_image(img_blocked, right_uv)
	blocker.visible = false
	var img_unblocked := await capture_image()
	var unblocked_r := patch_from_image(img_unblocked, right_uv)

	# Freeing the character clears the reflection cleanly without error.
	actor_skel.queue_free()
	var img_freed := await capture_image()
	var freed_r := patch_from_image(img_freed, right_uv)

	print("Anim offscreen rest L/R ", [rest_l, rest_r], " posed L/R ", [posed_l, posed_r], " blocked/unblocked/freed R ", [blocked_r, unblocked_r, freed_r])
	if rest_l.r - base_l.r < 0.08 or rest_l.r <= rest_l.b + 0.05 or not near_color(rest_r, base_r):
		fail("Offscreen textured character did not reflect on left at rest pose: L=%s R=%s base=%s" % [rest_l, rest_r, base_l])
		return
	if posed_r.r - base_r.r < 0.08 or posed_r.r <= posed_r.b + 0.05 or not near_color(posed_l, base_l):
		fail("Posed character reflection did not move right or left a rest-pose ghost: L=%s R=%s base=%s" % [posed_l, posed_r, base_l])
		return
	if not near_color(blocked_r, base_r) or unblocked_r.r - base_r.r < 0.08:
		fail("Opaque blocker did not occlude animated character reflection: blocked=%s unblocked=%s" % [blocked_r, unblocked_r])
		return
	if not near_color(freed_r, base_r):
		fail("Freeing animated character left stale reflection: %s vs %s" % [freed_r, base_r])
		return
	print("PASS Part 2: animated offscreen textured silhouette, pose motion, occlusion, hide/free")

	# ------------------------------------------------------------------
	# Part 3: Metal vs Dielectric, copper tint, roughness response,
	#         multi-surface metal/dielectric split, and curved copper pipe
	# ------------------------------------------------------------------
	var white_emitter: MeshInstance3D = slab(world, Vector3(10.0, 6.0, 0.2), Vector3(0.0, 0.0, 5.2))
	var em_mat := StandardMaterial3D.new()
	em_mat.albedo_color = Color.BLACK
	em_mat.emission_enabled = true
	em_mat.emission = Color.WHITE
	em_mat.emission_energy_multiplier = 1.2
	white_emitter.material_override = em_mat

	# Compare dielectric (left) vs copper metal (right) on ONE multi-surface ArrayMesh!
	mirror.visible = false
	var split_mesh := ArrayMesh.new()
	var left_box := BoxMesh.new()
	left_box.size = Vector3(3.5, 4.0, 0.2)
	var la := left_box.surface_get_arrays(0)
	var lv: PackedVector3Array = la[Mesh.ARRAY_VERTEX]
	for i in lv.size():
		lv[i].x -= 1.8
	la[Mesh.ARRAY_VERTEX] = lv
	split_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, la)

	var diel_mat := StandardMaterial3D.new()
	diel_mat.albedo_color = Color(0.15, 0.15, 0.15)
	diel_mat.metallic = 0.0
	diel_mat.roughness = 0.10
	split_mesh.surface_set_material(0, diel_mat)

	var right_box := BoxMesh.new()
	right_box.size = Vector3(3.5, 4.0, 0.2)
	var ra := right_box.surface_get_arrays(0)
	var rv: PackedVector3Array = ra[Mesh.ARRAY_VERTEX]
	for i in rv.size():
		rv[i].x += 1.8
	ra[Mesh.ARRAY_VERTEX] = rv
	split_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, ra)

	var copper_mat := StandardMaterial3D.new()
	copper_mat.albedo_color = Color.WHITE
	copper_mat.albedo_texture = make_solid_texture(Color(0.86, 0.48, 0.28))
	copper_mat.metallic = 1.0
	copper_mat.metallic_texture = make_solid_texture(Color(0.90, 0.90, 0.90))
	copper_mat.roughness = 0.10
	split_mesh.surface_set_material(1, copper_mat)

	var split_node := MeshInstance3D.new()
	split_node.mesh = split_mesh
	split_node.position = Vector3(0.0, 0.0, -0.1)
	world.add_child(split_node)

	effect.reflection_strength = 0.0
	var base_split := await capture_image()
	var base_diel := patch_from_image(base_split, left_uv)
	var base_cop := patch_from_image(base_split, right_uv)

	effect.reflection_strength = 1.0
	var img_smooth := await capture_image()
	var diel_smooth := patch_from_image(img_smooth, left_uv)
	var cop_smooth := patch_from_image(img_smooth, right_uv)

	# Forge copper roughness (~0.38) should still reflect visibly (and dimmer than 0.10).
	copper_mat.roughness = 0.38
	var img_satin := await capture_image()
	var cop_satin := patch_from_image(img_satin, right_uv)

	# High roughness (0.65 > max_roughness 0.52) must suppress reflection completely.
	copper_mat.roughness = 0.65
	var img_rough := await capture_image()
	var cop_rough := patch_from_image(img_rough, right_uv)

	var diel_delta := Color(diel_smooth.r - base_diel.r, diel_smooth.g - base_diel.g, diel_smooth.b - base_diel.b)
	var cop_smooth_delta := Color(cop_smooth.r - base_cop.r, cop_smooth.g - base_cop.g, cop_smooth.b - base_cop.b)
	var cop_satin_delta := Color(cop_satin.r - base_cop.r, cop_satin.g - base_cop.g, cop_satin.b - base_cop.b)
	var cop_rough_delta := Color(cop_rough.r - base_cop.r, cop_rough.g - base_cop.g, cop_rough.b - base_cop.b)

	print("Metal vs Dielectric deltas: diel=", diel_delta, " cop_0.10=", cop_smooth_delta, " cop_0.38=", cop_satin_delta, " cop_0.65=", cop_rough_delta)

	if cop_smooth_delta.r < diel_delta.r * 2.5 or cop_smooth_delta.r < 0.35:
		fail("Copper frontal reflectance was not strongly higher than dielectric: cop=%s diel=%s" % [cop_smooth_delta, diel_delta])
		return
	if cop_smooth_delta.r <= cop_smooth_delta.g * 1.4 or cop_smooth_delta.g <= cop_smooth_delta.b * 1.4:
		fail("Copper reflection did not exhibit warm copper metallic tint: %s" % cop_smooth_delta)
		return
	if absf(diel_delta.r - diel_delta.b) > 0.03:
		fail("Dielectric reflection lost neutral tint on multi-surface mesh: %s" % diel_delta)
		return
	if cop_satin_delta.r < 0.12 or cop_satin_delta.r >= cop_smooth_delta.r - 0.08:
		fail("Copper roughness 0.38 response out of expected monotonic range: smooth=%s satin=%s" % [cop_smooth_delta, cop_satin_delta])
		return
	if cop_rough_delta.r > 0.02:
		fail("Copper roughness 0.65 above max_roughness did not suppress reflection: %s" % cop_rough_delta)
		return
	print("PASS Part 3: metal vs dielectric, copper tint, multi-surface split, roughness response")

	# ------------------------------------------------------------------
	# Part 4: Zero AO self-occlusion from reflection-only animated character
	# ------------------------------------------------------------------
	split_node.visible = false
	white_emitter.visible = false
	var ao_wall: MeshInstance3D = slab(world, Vector3(8.0, 6.0, 0.2), Vector3(0.0, 0.0, -0.1))
	var ao_wall_mat := StandardMaterial3D.new()
	ao_wall_mat.albedo_color = Color(0.8, 0.8, 0.8)
	ao_wall.material_override = ao_wall_mat

	effect.reflection_strength = 0.0
	effect.strength = 1.0
	effect.radius = 2.5
	effect.samples = 16
	var ao_clear := await sample_patch()

	# Place a camera-excluded animated skinned character directly in front of the wall.
	# Because skinned characters default to reflection-only (mask 0x04), AO must NOT darken the wall.
	var ao_actor := make_skinned_actor(world, Vector3(2.5, 2.5, 0.4), Vector3(0.0, 0.0, 0.45), ao_wall_mat)
	var ao_mi: MeshInstance3D = ao_actor["mesh"]
	ao_mi.layers = 2
	var ao_with_char := await sample_patch()
	print("AO clear vs with reflection-only character ", [ao_clear, ao_with_char])
	if absf(ao_with_char.r - ao_clear.r) > 0.025:
		fail("Reflection-only skinned character caused AO occlusion: clear=%s with_char=%s" % [ao_clear, ao_with_char])
		return
	ao_actor["skeleton"].queue_free()
	ao_wall.visible = false
	await capture_image(2)

	# ------------------------------------------------------------------
	# Part 5: Curved copper cylinder pipe reflecting an animated character
	# ------------------------------------------------------------------
	var pipe := MeshInstance3D.new()
	var cyl := CylinderMesh.new()
	cyl.top_radius = 0.9
	cyl.bottom_radius = 0.9
	cyl.height = 4.2
	cyl.radial_segments = 32
	pipe.mesh = cyl
	pipe.position = Vector3(0.0, 0.0, -0.9)
	var pipe_mat := StandardMaterial3D.new()
	pipe_mat.albedo_color = Color(0.84, 0.45, 0.25)
	pipe_mat.metallic = 0.85
	pipe_mat.roughness = 0.36
	pipe.material_override = pipe_mat
	world.add_child(pipe)

	var mover_mat := StandardMaterial3D.new()
	mover_mat.albedo_color = Color.BLACK
	mover_mat.emission_enabled = true
	mover_mat.emission = Color(0.95, 0.95, 1.0)
	mover_mat.emission_energy_multiplier = 3.0
	var mover := make_skinned_actor(world, Vector3(0.9, 1.0, 0.4), Vector3(0.0, -0.8, 1.4), mover_mat)
	var mover_skel: Skeleton3D = mover["skeleton"]
	var mover_limb: int = mover["limb_idx"]

	effect.strength = 0.0
	effect.reflection_strength = 1.0
	effect.reflection_max_roughness = 0.52
	camera.look_at_from_position(Vector3(0.0, 0.0, 2.8), Vector3(0.0, 0.0, 0.0))

	var pipe_low_uv := Vector2(0.50, 0.62)
	var pipe_high_uv := Vector2(0.50, 0.38)
	var img_pipe_low := await capture_image()
	var low_at_low := patch_from_image(img_pipe_low, pipe_low_uv, 6)
	var high_at_low := patch_from_image(img_pipe_low, pipe_high_uv, 6)

	mover_skel.set_bone_pose_position(mover_limb, Vector3(0.0, 0.8, 1.4))
	var img_pipe_high := await capture_image()
	var low_at_high := patch_from_image(img_pipe_high, pipe_low_uv, 6)
	var high_at_high := patch_from_image(img_pipe_high, pipe_high_uv, 6)

	print("Curved copper pipe low_pose (low/high) ", [low_at_low, high_at_low], " high_pose (low/high) ", [low_at_high, high_at_high])
	if low_at_low.r - high_at_low.r < 0.08 or low_at_low.r <= low_at_low.b + 0.04:
		fail("Curved copper pipe did not reflect low-posed animated character with copper tint: low=%s high=%s" % [low_at_low, high_at_low])
		return
	if high_at_high.r - low_at_high.r < 0.08 or high_at_high.r <= high_at_high.b + 0.04:
		fail("Curved copper pipe reflection did not move upward with animated pose: low=%s high=%s" % [low_at_high, high_at_high])
		return

	mover_skel.queue_free()
	pipe.visible = false
	await capture_image(3)

	# ------------------------------------------------------------------
	# Part 6: Real SkeletonModifier3D pose capture during skeleton_updated,
	#         matching BoneAttachment3D equipment, and hidden/freed skeleton cleanup
	# ------------------------------------------------------------------
	mirror.visible = true
	camera.look_at_from_position(Vector3(0.0, 0.0, 3.0), Vector3.ZERO)
	effect.reflection_strength = 1.0
	effect.reflection_max_roughness = 0.52
	effect.offscreen_ambient = 0.45

	var mod_mat := StandardMaterial3D.new()
	mod_mat.albedo_color = Color.BLACK
	mod_mat.emission_enabled = true
	mod_mat.emission = Color(0.95, 0.25, 0.10)
	mod_mat.emission_energy_multiplier = 2.0

	# Base pose sits on the LEFT (x = -2.0, z = 5.0 behind camera), while
	# ShiftLimbModifier moves the limb +4.0m to the RIGHT (x = +2.0, z = 5.0)!
	var mod_actor := make_skinned_actor(world, Vector3(2.0, 2.6, 0.4), Vector3(-2.0, 0.0, 5.0), mod_mat)
	var mod_skel: Skeleton3D = mod_actor["skeleton"]
	var mod_limb: int = mod_actor["limb_idx"]

	# Attach a BoneAttachment3D + rigid equipment marker to the SAME bone so we
	# verify the skinned mesh matches BoneAttachment3D equipment in world space.
	var ba := BoneAttachment3D.new()
	ba.bone_name = "limb"
	mod_skel.add_child(ba)
	var equip_mat := StandardMaterial3D.new()
	equip_mat.albedo_color = Color.BLACK
	equip_mat.emission_enabled = true
	equip_mat.emission = Color(0.10, 0.95, 0.20)
	equip_mat.emission_energy_multiplier = 2.0
	var equip_mi := MeshInstance3D.new()
	var equip_box := BoxMesh.new()
	equip_box.size = Vector3(0.6, 0.6, 0.4)
	equip_mi.mesh = equip_box
	equip_mi.position = Vector3(0.0, 0.0, -0.35) # slightly closer to mirror on same bone
	equip_mi.material_override = equip_mat
	ba.add_child(equip_mi)

	var limb_mod := ShiftLimbModifier.new()
	limb_mod.target_bone = mod_limb
	limb_mod.world_offset = Vector3(4.0, 0.0, 0.0)
	mod_skel.add_child(limb_mod)

	# Baseline hidden
	mod_skel.visible = false
	var img_mod_base := await capture_image()
	var mod_base_l := patch_from_image(img_mod_base, left_uv)
	var mod_base_r := patch_from_image(img_mod_base, right_uv)

	# Visible with active modifier: BOTH skinned mesh (red) and BoneAttachment3D equipment (green)
	# must appear on the RIGHT (x = +2.0), with ZERO rest-pose ghost on the LEFT (x = -2.0)!
	mod_skel.visible = true
	var img_mod_right := await capture_image(12)
	var mod_right_l := patch_from_image(img_mod_right, left_uv)
	var mod_right_r := patch_from_image(img_mod_right, right_uv)
	# Also verify the skinned mesh specifically (hide equipment temporarily so only skinned red hits right).
	equip_mi.visible = false
	var img_mod_skin_only := await capture_image(10)
	var skin_only_l := patch_from_image(img_mod_skin_only, left_uv)
	var skin_only_r := patch_from_image(img_mod_skin_only, right_uv)
	var equip_world_x := ba.global_position.x
	print("SkeletonModifier3D right: ba_x=", equip_world_x, " with_equip L/R=", [mod_right_l, mod_right_r], " skin_only L/R=", [skin_only_l, skin_only_r])
	if absf(equip_world_x - 2.0) > 0.05:
		fail("BoneAttachment3D did not receive SkeletonModifier3D offset: x=%f" % equip_world_x)
		return
	if skin_only_r.r - mod_base_r.r < 0.15 or not near_color(skin_only_l, mod_base_l):
		fail("SkeletonModifier3D skinned mesh did not match modified pose / left rest ghost: L=%s R=%s base=%s" % [skin_only_l, skin_only_r, mod_base_l])
		return
	if mod_right_r.g - mod_base_r.g < 0.10:
		fail("BoneAttachment3D equipment did not align on right with modified limb: R=%s base=%s" % [mod_right_r, mod_base_r])
		return

	# Remote NPCs can hold the last rendered pose across multiple animation ticks.
	mod_skel.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	mod_skel.advance(0.016)
	var held := await capture_image(20)
	if absf(ba.global_position.x - 2.0) > 0.05 or not near_color(patch_from_image(held, right_uv), skin_only_r) or not near_color(patch_from_image(held, left_uv), mod_base_l):
		fail("Manual skeleton lost the held modifier pose or diverged from its attachment")
		return
	mod_skel.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_IDLE

	# Disabling modifier drops skinned mesh cleanly back to unmodified base pose (LEFT).
	limb_mod.active = false
	var img_mod_off := await capture_image(10)
	var mod_off_l := patch_from_image(img_mod_off, left_uv)
	var mod_off_r := patch_from_image(img_mod_off, right_uv)
	if mod_off_l.r - mod_base_l.r < 0.15 or not near_color(mod_off_r, mod_base_r):
		fail("Disabling SkeletonModifier3D did not restore base pose: L=%s R=%s" % [mod_off_l, mod_off_r])
		return

	# Re-enable modifier, then hide skeleton -> reflection disappears and watcher disconnects cleanly.
	limb_mod.active = true
	await capture_image(6)
	var conn_while_vis := mod_skel.skeleton_updated.get_connections().size()
	mod_skel.visible = false
	var img_mod_hid := await capture_image(8)
	var mod_hid_r := patch_from_image(img_mod_hid, right_uv)
	var conn_while_hid := mod_skel.skeleton_updated.get_connections().size()
	if not near_color(mod_hid_r, mod_base_r) or conn_while_hid >= conn_while_vis:
		fail("Hidden modified skeleton did not clear reflection or disconnect skeleton_updated: R=%s conns vis=%d hid=%d" % [mod_hid_r, conn_while_vis, conn_while_hid])
		return

	# Re-show and then free skeleton while modifier active -> clean teardown without error.
	mod_skel.visible = true
	await capture_image(8)
	mod_skel.queue_free()
	var img_mod_freed := await capture_image(8)
	var mod_freed_r := patch_from_image(img_mod_freed, right_uv)
	if not near_color(mod_freed_r, mod_base_r):
		fail("Freed modified skeleton left stale reflection: %s vs %s" % [mod_freed_r, mod_base_r])
		return
	print("PASS Part 6: SkeletonModifier3D capture, BoneAttachment3D equipment match, hidden/freed cleanup")

	# ------------------------------------------------------------------
	# Part 7: Per-hit UV texture detail, multi-surface trim, pose-aware lighting,
	#         movement, and strict darkness (zero fake glow) on offscreen character
	# ------------------------------------------------------------------
	var detail_rt := RtGeometry.new()
	if not detail_rt.call(&"supports_hit_shading"):
		fail("RtGeometry.supports_hit_shading() must return true")
		return
	detail_rt.clear_cache()

	# Build a 2-surface skinned actor completely behind camera (z = 5.0):
	# Surface 0 (left/right split): red-vs-blue horizontally split UV texture on a subdivided plane/box
	# Surface 1 (top strip): bright metallic gold trim (StandardMaterial3D, metallic=1.0, roughness=0.3)
	var det_skel := Skeleton3D.new()
	world.add_child(det_skel)
	var d_root := det_skel.add_bone("root")
	det_skel.set_bone_rest(d_root, Transform3D.IDENTITY)
	var d_limb := det_skel.add_bone("limb")
	det_skel.set_bone_parent(d_limb, d_root)
	det_skel.set_bone_rest(d_limb, Transform3D(Basis.IDENTITY, Vector3(0.0, 0.0, 5.0)))
	det_skel.reset_bone_poses()

	var det_mesh := ArrayMesh.new()
	var add_skinned_quad := func(x0: float, x1: float, y0: float, y1: float, z: float, mat: Material) -> void:
		# 4x2 subdivided front-facing quad facing -Z (toward the mirror at z = 0)
		var verts := PackedVector3Array()
		var norms := PackedVector3Array()
		var uvs := PackedVector2Array()
		var idxs := PackedInt32Array()
		var bones := PackedInt32Array()
		var weights := PackedFloat32Array()
		var cols := 4
		var rows := 2
		for r in range(rows + 1):
			var v := float(r) / float(rows)
			var y := lerpf(y0, y1, v)
			for c in range(cols + 1):
				var u := float(c) / float(cols)
				var x := lerpf(x0, x1, u)
				verts.append(Vector3(x, y, z))
				norms.append(Vector3(0.0, 0.0, -1.0))
				uvs.append(Vector2(u, v))
				bones.append_array(PackedInt32Array([1, 0, 0, 0]))
				weights.append_array(PackedFloat32Array([1.0, 0.0, 0.0, 0.0]))
		var stride := cols + 1
		for r in rows:
			for c in cols:
				var a := r * stride + c
				var b := a + 1
				var d := a + stride
				var e := d + 1
				idxs.append_array(PackedInt32Array([a, b, e, a, e, d]))
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = verts
		arr[Mesh.ARRAY_NORMAL] = norms
		arr[Mesh.ARRAY_TEX_UV] = uvs
		arr[Mesh.ARRAY_INDEX] = idxs
		arr[Mesh.ARRAY_BONES] = bones
		arr[Mesh.ARRAY_WEIGHTS] = weights
		var sidx := det_mesh.get_surface_count()
		det_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		det_mesh.surface_set_material(sidx, mat)

	# Split UV texture: left half (u < 0.5) bright red, right half (u >= 0.5) bright blue.
	var split_img := Image.create(32, 16, false, Image.FORMAT_RGBA8)
	for py in 16:
		for px in 32:
			split_img.set_pixel(px, py, Color(0.95, 0.08, 0.05) if px < 16 else Color(0.05, 0.12, 0.95))
	var split_tex := ImageTexture.create_from_image(split_img)
	var split_mat := StandardMaterial3D.new()
	split_mat.albedo_color = Color.WHITE
	split_mat.albedo_texture = split_tex
	split_mat.roughness = 0.75
	split_mat.cull_mode = BaseMaterial3D.CULL_DISABLED

	# Second surface: bright metallic gold trim strip above the split panel.
	var gold_mat := StandardMaterial3D.new()
	gold_mat.albedo_color = Color(0.95, 0.80, 0.25)
	gold_mat.metallic = 1.0
	gold_mat.roughness = 0.30
	gold_mat.cull_mode = BaseMaterial3D.CULL_DISABLED

	add_skinned_quad.call(-2.6, 2.6, -1.6, 0.4, 5.0, split_mat)
	add_skinned_quad.call(-2.6, 2.6, 0.4, 1.8, 5.0, gold_mat)

	var det_skin := Skin.new()
	det_skin.add_named_bind("root", Transform3D.IDENTITY)
	det_skin.add_named_bind("limb", Transform3D(Basis.IDENTITY, Vector3(0.0, 0.0, -5.0)))

	var det_mi := MeshInstance3D.new()
	det_mi.mesh = det_mesh
	det_mi.skin = det_skin
	det_mi.skeleton = NodePath("..")
	det_skel.add_child(det_mi)

	# Directional light shining from above/mirror-side onto the offscreen actor's front (-Z normal),
	# angled high enough (+Y) to clear the mirror wall so direct sun + GGX specular hit cleanly.
	var det_sun := DirectionalLight3D.new()
	det_sun.light_color = Color.WHITE
	det_sun.light_energy = 1.8
	det_sun.look_at_from_position(Vector3.ZERO, Vector3(0.0, -0.85, 0.52))
	world.add_child(det_sun)

	mirror.visible = true
	camera.look_at_from_position(Vector3(0.0, 0.0, 3.0), Vector3.ZERO)
	effect.reflection_strength = 1.0
	effect.reflection_max_roughness = 0.52
	effect.offscreen_ambient = 0.35
	effect.reflection_sun_direction = det_sun.global_basis.z.normalized()
	effect.reflection_sun_color = Color(1.8, 1.8, 1.8, 1.0)
	effect.reflection_sky_ambient = Color(0.35, 0.35, 0.38, 1.0)
	effect.reflection_ground_ambient = Color(0.20, 0.20, 0.22, 1.0)

	var det_left_uv := Vector2(0.36, 0.58)
	var det_right_uv := Vector2(0.64, 0.58)
	var det_top_uv := Vector2(0.50, 0.41)

	det_mi.visible = false
	var img_det_base := await capture_image()
	var det_base_l := patch_from_image(img_det_base, det_left_uv, 8)
	var det_base_r := patch_from_image(img_det_base, det_right_uv, 8)
	var det_base_t := patch_from_image(img_det_base, det_top_uv, 8)

	det_mi.visible = true
	var img_det_lit := await capture_image()
	var det_l := patch_from_image(img_det_lit, det_left_uv, 8)
	var det_r := patch_from_image(img_det_lit, det_right_uv, 8)
	var det_t := patch_from_image(img_det_lit, det_top_uv, 8)

	# Pose movement: shift limb -1.8m in X so the blue right half moves over the center-left sample!
	det_skel.set_bone_pose_position(d_limb, Vector3(-1.8, 0.0, 5.0))
	var img_det_moved := await capture_image()
	var det_moved_c := patch_from_image(img_det_moved, Vector2(0.46, 0.58), 8)
	det_skel.set_bone_pose_position(d_limb, Vector3(0.0, 0.0, 5.0))

	# Darkness check: zero directional light and zero ambient -> non-emissive actor MUST reflect pure black!
	effect.offscreen_ambient = 0.0
	effect.reflection_sun_color = Color(0.0, 0.0, 0.0, 1.0)
	effect.reflection_sky_ambient = Color(0.0, 0.0, 0.0, 1.0)
	effect.reflection_ground_ambient = Color(0.0, 0.0, 0.0, 1.0)
	var img_det_dark := await capture_image()
	var det_dark_l := patch_from_image(img_det_dark, det_left_uv, 8)
	var det_dark_t := patch_from_image(img_det_dark, det_top_uv, 8)

	print("Part 7 per-hit detail L(red)/R(blue)/T(gold)/moved/dark ", [det_l, det_r, det_t, det_moved_c, det_dark_l, det_dark_t])
	if det_l.r - det_base_l.r < 0.15 or det_l.r <= det_l.b + 0.12:
		fail("Part 7 left UV side did not reflect red texture detail: %s vs base %s" % [det_l, det_base_l])
		return
	if det_r.b - det_base_r.b < 0.15 or det_r.b <= det_r.r + 0.12:
		fail("Part 7 right UV side did not reflect blue texture detail (flat average regression?): %s vs base %s" % [det_r, det_base_r])
		return
	if det_t.r - det_base_t.r < 0.10 or det_t.g - det_base_t.g < 0.08 or det_t.g <= det_t.b + 0.05:
		fail("Part 7 second surface metallic gold trim did not reflect distinct warm gold: %s vs base %s" % [det_t, det_base_t])
		return
	if det_moved_c.b <= det_moved_c.r + 0.08:
		fail("Part 7 posed limb movement did not shift blue half across center: %s" % det_moved_c)
		return
	if not near_color(det_dark_l, det_base_l) or not near_color(det_dark_t, det_base_t):
		fail("Part 7 non-emissive offscreen character leaked light in darkness: L=%s T=%s base=%s" % [det_dark_l, det_dark_t, det_base_l])
		return
	det_skel.queue_free()
	det_sun.queue_free()
	print("PASS Part 7: per-hit UV detail, multi-surface metallic trim, pose movement, strict zero in darkness")

	effect.queue_free()
	world.queue_free()
	await capture_image(4)
	print("PASS characters_metals (blend modes, crowd churn, edit invalidation, texture bounds, skinning, modifier3d, equipment match, metal vs dielectric, copper tint, roughness, zero AO self-occlusion, curved copper pipe, per-hit UV/multi-surface/lighting/darkness)")
	quit()
