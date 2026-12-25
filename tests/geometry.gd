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
