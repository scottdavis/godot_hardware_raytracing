extends SceneTree

# Exercise the actual demo, including the depth texture upload and pause controls.
func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	var demo = preload("res://demo.tscn").instantiate()
	root.add_child(demo)
	for frame in 12:
		await process_frame
	var stats: PackedInt64Array = demo.rt.cache_stats()
	if stats[0] != 1 or stats[1] != 2 or stats[2] < 2 or stats[3] != 1:
		fail("Unexpected animated capture counters " + str(stats))
		return
	var toggle := InputEventKey.new()
	toggle.keycode = KEY_SPACE
	toggle.pressed = true
	demo._input(toggle)
	await process_frame
	var frozen: PackedInt64Array = demo.rt.cache_stats()
	var before: PackedByteArray = demo.texture.get_image().get_data()
	var drag := InputEventMouseMotion.new()
	drag.button_mask = MOUSE_BUTTON_MASK_LEFT
	drag.relative = Vector2(50, 0)
	demo._input(drag)
	await process_frame
	await process_frame
	if demo.rt.cache_stats() != frozen or before == demo.texture.get_image().get_data():
		fail("Pan should change the depth texture without rebuilding geometry")
		return
	print("PASS animated depth, pause and pan ", frozen)
	quit()

func fail(message: String) -> void:
	push_error(message)
	quit(1)
