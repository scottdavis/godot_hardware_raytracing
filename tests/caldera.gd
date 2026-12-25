extends SceneTree

func _initialize() -> void:
	run.call_deferred()

func press(key: Key) -> void:
	var event := InputEventKey.new()
	event.keycode = key
	event.pressed = true
	root.push_input(event)
	event.pressed = false
	root.push_input(event)
	for i in 6:
		await process_frame

func run() -> void:
	change_scene_to_file("res://ao_demo.tscn")
	await scene_changed
	await process_frame
	if not current_scene.get("_caldera"):
		fail("Expected the caldera at startup")
		return
	await press(KEY_H)
	if current_scene.get_node("HudLayer").visible:
		fail("H did not hide the controls")
		return
	await press(KEY_P)
	var light := current_scene.get_node("KeyLight") as DirectionalLight3D
	var rotation := light.rotation
	await process_frame
	if light.rotation != rotation:
		fail("Sun moved while paused")
		return
	if "--require-rt" in OS.get_cmdline_user_args():
		if light.shadow_enabled:
			fail("Expected hardware sun shadows")
			return
		await RenderingServer.frame_post_draw
		var shadowed := root.get_texture().get_image()
		await press(KEY_S)
		await RenderingServer.frame_post_draw
		var lit := root.get_texture().get_image()
		var brighter := 0
		var total := 0
		for y in range(0, lit.get_height(), 8):
			for x in range(0, lit.get_width(), 8):
				total += 1
				if lit.get_pixel(x,y).get_luminance() - shadowed.get_pixel(x,y).get_luminance() > 0.04:
					brighter += 1
		print("Sun shadow coverage ", brighter, " / ", total)
		if brighter < total * 0.01:
			fail("Sun shadows barely visible in the opening shot")
			return
	await press(KEY_B)
	if not current_scene or current_scene.get("_caldera"):
		fail("Cannot switch to courtyard")
		return
	await press(KEY_B)
	if not current_scene or not current_scene.get("_caldera"):
		fail("Cannot return to caldera")
		return
	print("PASS caldera lighting controls and scene switching")
	quit()

func fail(message: String) -> void:
	push_error(message)
	quit(1)
