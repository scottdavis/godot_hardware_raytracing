extends SceneTree

func _initialize() -> void:
	run.call_deferred()

func press(code: Key) -> void:
	var event := InputEventKey.new()
	event.keycode = code
	event.pressed = true
	root.push_input(event)
	event.pressed = false
	root.push_input(event)
	await process_frame

func run() -> void:
	preload("res://ao_demo.gd").show_caldera = false
	var demo: Node = preload("res://ao_demo.tscn").instantiate()
	root.add_child(demo)
	await process_frame
	var camera := demo.get_node("Camera3D") as Camera3D
	var light := demo.get_node("KeyLight") as DirectionalLight3D
	var effect: Node
	for child in camera.get_children():
		if child.has_method("support_message"):
			effect = child
	if not effect:
		fail("Missing camera effect")
		return
	if not effect.call("is_supported"):
		if not light.shadow_enabled:
			fail("Missing raster fallback")
			return
		print("PASS courtyard raster fallback")
		quit(2 if "--require-rt" in OS.get_cmdline_user_args() else 0)
		return
	if light.shadow_enabled or effect.get("sun") != light or not effect.get("temporal"):
		fail("Unexpected courtyard lighting defaults")
		return
	DisplayServer.window_set_size(Vector2i(640, 640))
	await press(KEY_P)
	var hint := demo.get("_hint_label") as Label
	var bounds := hint.get_global_rect()
	if bounds.position.x < 0 or bounds.end.x > root.get_visible_rect().size.x:
		fail("Control hints exceed the viewport")
		return
	if effect.get("reflection_strength") != 1.0:
		fail("Expected a reflective courtyard floor")
		return
	var rig := demo.find_child("OverheadLights", true, false) as Node3D
	if not rig or rig.get_child_count() != 3:
		fail("Missing overhead reflection targets")
		return
	for child in rig.get_children():
		var strip := child as MeshInstance3D
		for corner in 8:
			var point := strip.to_global(strip.get_aabb().get_endpoint(corner))
			if camera.is_position_behind(point) or camera.unproject_position(point).y >= 0:
				fail("Expected the overhead lights above the camera frame")
				return
	# Freeze stochastic samples while comparing the two versions of the floor.
	await press(KEY_T)
	var with_strips := await capture_floor()
	await press(KEY_O)
	var without_strips := await capture_floor()
	await press(KEY_T)
	var cyan := 0
	var amber := 0
	for y in range(with_strips.get_height() / 2, with_strips.get_height(), 2):
		for x in range(0, with_strips.get_width(), 2):
			var delta := with_strips.get_pixel(x, y) - without_strips.get_pixel(x, y)
			if delta.b > 0.08 and delta.b > delta.r + 0.05:
				cyan += 1
			if delta.r > 0.08 and delta.r > delta.b + 0.05:
				amber += 1
	print("Reflected cyan and amber samples ", [cyan, amber])
	if cyan < 10 or amber < 10:
		fail("Overhead strips did not reflect in the courtyard floor")
		return
	if effect.get("offscreen_reflections") or effect.get("reflection_strength") != 1.0:
		fail("O should only disable off-screen hits")
		return
	await press(KEY_O)
	if not effect.get("offscreen_reflections"):
		fail("O did not restore off-screen hits")
		return
	await press(KEY_F)
	if effect.get("reflection_strength") != 0.0:
		fail("Could not disable courtyard reflections")
		return
	await press(KEY_SPACE)
	if effect.get("strength") != 0 or effect.get("sun_strength") <= 0:
		fail("Space must disable only AO")
		return
	await press(KEY_S)
	if effect.get("sun_strength") != 0:
		fail("S must disable sunlight shadows")
		return
	await press(KEY_T)
	await press(KEY_SPACE)
	if effect.get("temporal") or effect.get("strength") <= 0 or effect.get("sun_strength") != 0:
		fail("T and Space must remain independent")
		return
	await press(KEY_S)
	await press(KEY_T)
	if not effect.get("temporal") or effect.get("sun_strength") <= 0:
		fail("Unable to restore defaults")
		return
	var sun_strength := demo.get("_sun_strength_slider") as HSlider
	var ao_strength := demo.get("_strength_slider") as HSlider
	sun_strength.value = 0
	ao_strength.value = 0
	if effect.get("strength") != 0 or effect.get("sun_strength") != 0:
		fail("Zero strength did not disable both effects")
		return
	await press(KEY_S)
	await press(KEY_SPACE)
	if sun_strength.value <= 0 or ao_strength.value <= 0:
		fail("Hotkeys did not restore the sliders after zero strength")
		return
	await press(KEY_S)
	sun_strength.value = 0.37
	if not is_equal_approx(effect.get("sun_strength"), 0.37):
		fail("Dragging the sun slider did not re-enable the effect")
		return
	print("PASS courtyard sunlight, temporal, AO and slider controls")
	quit()

func capture_floor() -> Image:
	for i in 6:
		await RenderingServer.frame_post_draw
	return root.get_texture().get_image()

func fail(message: String) -> void:
	push_error(message)
	quit(1)
