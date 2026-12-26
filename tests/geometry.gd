extends SceneTree

func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	var rt := RtGeometry.new()
	var mesh := BoxMesh.new()
	var parent := Node3D.new()
	root.add_child(parent)
	parent.position.x = 4
	var first := MeshInstance3D.new()
	var second := MeshInstance3D.new()
	first.mesh = mesh
	second.mesh = mesh
	parent.add_child(first)
	parent.add_child(second)
	second.position.x = 2
	var before := mesh.changed.get_connections().size()
	var faces: PackedVector3Array = rt.collect_faces(root)
	if faces.size() != 72 or mesh.changed.get_connections().size() != before + 1:
		fail("Expected two instances and one shared resource listener")
		return
	second.hide()
	mesh.size = Vector3(4, 1, 1)
	faces = rt.collect_faces(root)
	if faces.size() != 36:
		fail("Expected only the visible mesh")
		return
	for point in faces:
		if not is_equal_approx(absf(point.x - 4), 2):
			fail("Expected edited vertices in parent space")
			return
	first.material_override = ShaderMaterial.new()
	first.set_meta(&"rt_reflection_color", Color(2.0, 0.4, 0.0))
	var snapshot: RefCounted = rt.call(&"snapshot_with_materials", parent, 0.18)
	first.set_meta(&"rt_reflection_color", Color(0.0, 0.0, 3.0))
	var original: PackedFloat32Array = snapshot.call(&"reflection_materials")
	var changed: RefCounted = rt.call(&"snapshot_with_materials", parent, 0.18)
	var updated: PackedFloat32Array = changed.call(&"reflection_materials")
	if original != PackedFloat32Array([2.0, 0.4, 0.0, 1.0]) or updated != PackedFloat32Array([0, 0, 3, 1]):
		fail("Expected independent HDR material snapshots for the visible instance")
		return
	first.remove_meta(&"rt_reflection_color")
	var unsupported: RefCounted = rt.call(&"snapshot_with_materials", parent, 0.18)
	var fallback: PackedFloat32Array = unsupported.call(&"reflection_materials")
	if fallback != PackedFloat32Array([0, 0, 0, 0]):
		fail("Unsupported shader materials must not retain stale colors")
		return
	var multi := ArrayMesh.new()
	for i in 2:
		multi.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, mesh.surface_get_arrays(0))
		multi.surface_set_material(i, StandardMaterial3D.new())
	first.mesh = multi
	first.material_override = null
	var mixed: RefCounted = rt.call(&"snapshot_with_materials", parent, 0.18)
	if mixed.call(&"reflection_materials") != PackedFloat32Array([0, 0, 0, 0]):
		fail("Multiple surfaces require one explicit instance color")
		return
	if mixed.call(&"has_transmissive") or not mixed.call(&"transmission_materials").is_empty():
		fail("All-opaque multi-surface mesh must stay on the opaque fast path")
		return
	# Turning surface 1 into transmissive glass splits the multi-surface mesh into
	# one opaque group instance + one transmissive surface instance.
	var glass := StandardMaterial3D.new()
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS
	glass.albedo_color = Color(0.2, 0.8, 0.8, 0.4)
	glass.roughness = 0.08
	first.set_surface_override_material(1, glass)
	var split_frame: RefCounted = rt.call(&"snapshot_with_materials", parent, 0.18)
	var split_trans: PackedFloat32Array = split_frame.call(&"transmission_materials")
	if not split_frame.call(&"has_transmissive") or split_trans.size() != 8 or split_trans[3] != 0.0 or split_trans[7] != 1.0:
		fail("Expected opaque + transmissive split for multi-surface glass: %s" % [split_trans])
		return
	first.set_surface_override_material(1, null)
	# Alpha-scissor cutout must not classify as transmissive.
	var cutout := StandardMaterial3D.new()
	cutout.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	cutout.albedo_color = Color(1.0, 1.0, 1.0, 0.4)
	first.mesh = mesh
	first.material_override = cutout
	var cutout_frame: RefCounted = rt.call(&"snapshot", parent)
	if cutout_frame.call(&"has_transmissive"):
		fail("ALPHA_SCISSOR material must not classify as transmissive")
		return
	# Explicit rt_transmission_color overrides custom shaders; black forces opaque.
	first.material_override = ShaderMaterial.new()
	first.set_meta(&"rt_transmission_color", Color(0.2, 0.6, 0.5))
	var meta_frame: RefCounted = rt.call(&"snapshot", parent)
	var meta_trans: PackedFloat32Array = meta_frame.call(&"transmission_materials")
	if not meta_frame.call(&"has_transmissive") or meta_trans.size() != 4 or not is_equal_approx(meta_trans[1], 0.6):
		fail("Expected rt_transmission_color metadata to mark ShaderMaterial transmissive: %s" % [meta_trans])
		return
	first.set_meta(&"rt_transmission_color", Color(0.0, 0.0, 0.0))
	if rt.call(&"snapshot", parent).call(&"has_transmissive"):
		fail("Black rt_transmission_color must force opaque")
		return
	first.remove_meta(&"rt_transmission_color")
	first.material_override = null
	parent.hide()
	if not rt.collect_faces(root).is_empty() or mesh.changed.get_connections().size() != before:
		fail("Invisible subtrees should release cached geometry")
		return
	parent.show()
	rt.collect_faces(root)
	rt.clear_cache()
	if mesh.changed.get_connections().size() != before:
		fail("clear_cache left a mesh listener behind")
		return
	print("PASS shared geometry, edits, visibility, cleanup")
	quit()

func fail(message: String) -> void:
	push_error(message)
	quit(1)
