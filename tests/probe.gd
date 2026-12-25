extends SceneTree

func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	var rt := RtGeometry.new()
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.position = Vector3(1, 0, 1)
	root.add_child(box)
	var hidden := MeshInstance3D.new()
	hidden.mesh = BoxMesh.new()
	hidden.hide()
	box.add_child(hidden)
	var faces: PackedVector3Array = rt.collect_faces(root)
	if faces.size() != 36 or not is_equal_approx(faces[0].x, 0.5) and not is_equal_approx(faces[0].x, 1.5):
		push_error("Unexpected world-space geometry")
		quit(1)
		return
	if not rt.is_supported():
		print("PASS geometry, SKIP hardware (no ray queries)")
		quit(2 if "--require-rt" in OS.get_cmdline_user_args() else 0)
		return
	for offset in [0, 1]:
		box.position.z = 1 + offset
		var depth: PackedFloat32Array = rt.trace_depth(root, Vector3(0, 0, 5), 4.0, 64)
		if depth.size() != 4096 or depth[32 * 64 + 32] != -1.0 or not is_equal_approx(depth[32 * 64 + 48], 3.5 - offset):
			push_error("Unexpected depth buffer: " + str(depth.size()))
			quit(1)
			return
		print("PASS hit ", depth[32 * 64 + 48], ", miss ", depth[32 * 64 + 32])
	quit()
