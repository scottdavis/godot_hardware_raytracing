extends SceneTree

const SPAN: float = 4.0
const ORIGIN_DEFAULT: Vector3 = Vector3(0.0, 0.0, 5.0)
const ORIGIN_MOVED: Vector3 = Vector3(1.0, 0.0, 6.0)
const ORIGIN_AFTER_CLEAR: Vector3 = Vector3(0.0, 0.0, 6.0)

func _initialize() -> void:
	run.call_deferred()

func _fail(message: String) -> void:
	push_error(message)
	quit(1)

func _expect_stats(
	label: String,
	rt: RtGeometry,
	pipelines: int,
	blas: int,
	tlas: int,
	outputs: int,
) -> bool:
	var stats: PackedInt64Array = rt.cache_stats()
	var expected: PackedInt64Array = PackedInt64Array([pipelines, blas, tlas, outputs])
	if stats.size() != 4 or stats[0] != pipelines or stats[1] != blas or stats[2] != tlas or stats[3] != outputs:
		_fail("%s: expected cache_stats %s, got %s" % [label, str(expected), str(stats)])
		return false
	return true

func _expect_size(label: String, depth: PackedFloat32Array, size: int) -> bool:
	var expected_len: int = size * size
	if depth.size() != expected_len:
		_fail("%s: expected depth length %d, got %d" % [label, expected_len, depth.size()])
		return false
	return true

func _expect_pixel(
	label: String,
	depth: PackedFloat32Array,
	size: int,
	x: int,
	y: int,
	expected: float,
) -> bool:
	var actual: float = depth[y * size + x]
	if expected < 0.0:
		if actual != -1.0:
			_fail("%s: pixel (%d, %d) expected miss -1.0, got %f" % [label, x, y, actual])
			return false
		return true
	if not is_equal_approx(actual, expected):
		_fail("%s: pixel (%d, %d) expected hit %f, got %f" % [label, x, y, expected, actual])
		return false
	return true

func _expect_all_misses(label: String, depth: PackedFloat32Array, size: int) -> bool:
	if not _expect_size(label, depth, size):
		return false
	for i: int in depth.size():
		var value: float = depth[i]
		if value != -1.0:
			var x: int = i % size
			var y: int = i / size
			_fail("%s: expected all misses, got %f at (%d, %d)" % [label, value, x, y])
			return false
	return true

func run() -> void:
	var rt: RtGeometry = RtGeometry.new()
	if not _expect_stats("initial", rt, 0, 0, 0, 0):
		return

	if not rt.is_supported():
		rt.clear_cache()
		if not _expect_stats("initial_clear", rt, 0, 0, 0, 0):
			return
		print("PASS cache_stats initial, SKIP hardware (no ray queries)")
		quit(2 if OS.get_cmdline_user_args().has("--require-rt") else 0)
		return

	var shared_mesh: BoxMesh = BoxMesh.new()
	shared_mesh.size = Vector3(1.0, 1.0, 1.0)

	var box_a: MeshInstance3D = MeshInstance3D.new()
	box_a.mesh = shared_mesh
	box_a.position = Vector3(1.0, 0.0, 1.0)
	root.add_child(box_a)

	# 1. Cold trace: builds pipeline, BLAS, TLAS, and 64x64 output.
	var depth: PackedFloat32Array = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 64)
	if not _expect_size("cold", depth, 64):
		return
	if not _expect_pixel("cold", depth, 64, 32, 32, -1.0):
		return
	if not _expect_pixel("cold", depth, 64, 48, 32, 3.5):
		return
	if not _expect_stats("cold", rt, 1, 1, 1, 1):
		return
	print("PASS cold ", rt.cache_stats())

	# 2. Unchanged scene: full cache hit.
	depth = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 64)
	if not _expect_size("unchanged", depth, 64):
		return
	if not _expect_pixel("unchanged", depth, 64, 32, 32, -1.0):
		return
	if not _expect_pixel("unchanged", depth, 64, 48, 32, 3.5):
		return
	if not _expect_stats("unchanged", rt, 1, 1, 1, 1):
		return
	print("PASS unchanged ", rt.cache_stats())

	# 3. Camera movement: push constants only, no rebuilds or reallocations.
	depth = rt.trace_depth(root, ORIGIN_MOVED, SPAN, 64)
	if not _expect_size("camera_move", depth, 64):
		return
	if not _expect_pixel("camera_move", depth, 64, 32, 32, 4.5):
		return
	if not _expect_pixel("camera_move", depth, 64, 48, 32, -1.0):
		return
	if not _expect_stats("camera_move", rt, 1, 1, 1, 1):
		return
	print("PASS camera_move ", rt.cache_stats())

	# 4. Moved box: rebuilds TLAS only, reuses pipeline, BLAS, and output.
	box_a.position = Vector3(1.0, 0.0, 2.0)
	depth = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 64)
	if not _expect_size("moved_box", depth, 64):
		return
	if not _expect_pixel("moved_box", depth, 64, 32, 32, -1.0):
		return
	if not _expect_pixel("moved_box", depth, 64, 48, 32, 2.5):
		return
	if not _expect_stats("moved_box", rt, 1, 1, 2, 1):
		return
	print("PASS moved_box ", rt.cache_stats())

	# 5. Resize: allocates 128x128 output only, reuses pipeline, BLAS, and TLAS.
	depth = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 128)
	if not _expect_size("resize", depth, 128):
		return
	if not _expect_pixel("resize", depth, 128, 64, 64, -1.0):
		return
	if not _expect_pixel("resize", depth, 128, 96, 64, 2.5):
		return
	if not _expect_stats("resize", rt, 1, 1, 2, 2):
		return
	print("PASS resize ", rt.cache_stats())

	# 6. Repeated instances sharing the same mesh: rebuilds TLAS only, reuses single BLAS.
	var box_b: MeshInstance3D = MeshInstance3D.new()
	box_b.mesh = shared_mesh
	box_b.position = Vector3(-1.0, 0.0, 1.0)
	root.add_child(box_b)
	depth = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 128)
	if not _expect_size("shared_mesh", depth, 128):
		return
	if not _expect_pixel("shared_mesh", depth, 128, 64, 64, -1.0):
		return
	if not _expect_pixel("shared_mesh", depth, 128, 96, 64, 2.5):
		return
	if not _expect_pixel("shared_mesh", depth, 128, 32, 64, 3.5):
		return
	if not _expect_stats("shared_mesh", rt, 1, 1, 3, 2):
		return
	print("PASS shared_mesh ", rt.cache_stats())

	# 7. Mesh size edit in place: rebuilds shared BLAS once and TLAS once.
	shared_mesh.size = Vector3(1.0, 1.0, 2.0)
	depth = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 128)
	if not _expect_size("mesh_edit", depth, 128):
		return
	if not _expect_pixel("mesh_edit", depth, 128, 64, 64, -1.0):
		return
	if not _expect_pixel("mesh_edit", depth, 128, 96, 64, 2.0):
		return
	if not _expect_pixel("mesh_edit", depth, 128, 32, 64, 3.0):
		return
	if not _expect_stats("mesh_edit", rt, 1, 2, 4, 2):
		return
	print("PASS mesh_edit ", rt.cache_stats())

	# Verify the new TLAS is still usable after the previous BLAS is freed.
	var reused: PackedFloat32Array = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 128)
	if reused != depth:
		_fail("Depth changed after retiring the old geometry")
		return
	if not _expect_stats("mesh_edit_reuse", rt, 1, 2, 4, 2):
		return
	print("PASS mesh_edit_reuse ", rt.cache_stats())

	# 8. Hide all instances: returns all misses without rebuilding pipeline, BLAS, TLAS, or output.
	box_a.hide()
	box_b.hide()
	depth = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 128)
	if not _expect_all_misses("hide_all", depth, 128):
		return
	if not _expect_stats("hide_all", rt, 1, 2, 4, 2):
		return
	print("PASS hide_all ", rt.cache_stats())

	# 9. Clear cache resets stats to zero; subsequent traces rebuild once then reuse.
	rt.clear_cache()
	if not _expect_stats("cleared", rt, 0, 0, 0, 0):
		return

	box_a.show()
	box_b.show()
	depth = rt.trace_depth(root, ORIGIN_DEFAULT, SPAN, 64)
	if not _expect_size("after_clear_build", depth, 64):
		return
	if not _expect_pixel("after_clear_build", depth, 64, 32, 32, -1.0):
		return
	if not _expect_pixel("after_clear_build", depth, 64, 48, 32, 2.0):
		return
	if not _expect_pixel("after_clear_build", depth, 64, 16, 32, 3.0):
		return
	if not _expect_stats("after_clear_build", rt, 1, 1, 1, 1):
		return
	print("PASS after_clear_build ", rt.cache_stats())

	depth = rt.trace_depth(root, ORIGIN_AFTER_CLEAR, SPAN, 64)
	if not _expect_size("after_clear_reuse", depth, 64):
		return
	if not _expect_pixel("after_clear_reuse", depth, 64, 32, 32, -1.0):
		return
	if not _expect_pixel("after_clear_reuse", depth, 64, 48, 32, 3.0):
		return
	if not _expect_pixel("after_clear_reuse", depth, 64, 16, 32, 4.0):
		return
	if not _expect_stats("after_clear_reuse", rt, 1, 1, 1, 1):
		return
	print("PASS after_clear_reuse ", rt.cache_stats())

	print("PASS cache_probe")
	quit(0)
