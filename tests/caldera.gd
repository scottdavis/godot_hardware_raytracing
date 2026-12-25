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
	var caldera: Node = current_scene.get("_caldera")
	caldera.call("animate", 0.0)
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
		await press(KEY_T)
		for i in 4:
			await RenderingServer.frame_post_draw
		var reflected := root.get_texture().get_image()
		var effect: Node = current_scene.get("_ao")
		if effect.get("reflection_strength") != 1.0:
			fail("Expected reflections enabled at startup")
			return
		await press(KEY_F)
		if effect.get("reflection_strength") != 0.0:
			fail("F did not disable reflections")
			return
		await RenderingServer.frame_post_draw
		lit = root.get_texture().get_image()
		var highlights := 0
		for y in range(0, lit.get_height(), 4):
			for x in range(0, lit.get_width(), 4):
				if reflected.get_pixel(x,y).r - lit.get_pixel(x,y).r > 0.03:
					highlights += 1
		print("Reflected highlights ", highlights)
		var sampled := ceili(lit.get_width() / 4.0) * ceili(lit.get_height() / 4.0)
		if highlights < 20 or highlights > sampled * 0.4:
			fail("Expected visible reflections on the caldera rocks")
			return
		await press(KEY_G)
		await RenderingServer.frame_post_draw
		var ao_only := root.get_texture().get_image()
		await press(KEY_SPACE)
		await RenderingServer.frame_post_draw
		var bare := root.get_texture().get_image()
		caldera.call("animate", 4.0)
		light.rotation = rotation
		for i in 4:
			await RenderingServer.frame_post_draw
		var moved := root.get_texture().get_image()
		await press(KEY_SPACE)
		await RenderingServer.frame_post_draw
		var moved_ao := root.get_texture().get_image()
		var bounced := 0
		var changing_contacts := 0
		for y in range(0, lit.get_height(), 6):
			for x in range(0, lit.get_width(), 6):
				if lit.get_pixel(x,y).r - ao_only.get_pixel(x,y).r > 0.05:
					bounced += 1
				# Subtract each frame's own unoccluded reference to isolate AO.
				var before := bare.get_pixel(x,y).get_luminance() - ao_only.get_pixel(x,y).get_luminance()
				var after := moved.get_pixel(x,y).get_luminance() - moved_ao.get_pixel(x,y).get_luminance()
				var base_delta := bare.get_pixel(x,y).get_luminance() - moved.get_pixel(x,y).get_luminance()
				if absf(base_delta) < 0.015 and absf(before - after) > 0.025:
					changing_contacts += 1
		print("Bounced red and changing AO samples ", [bounced, changing_contacts])
		if bounced < 100 or changing_contacts < 30:
			fail("Expected visible bounced light and moving AO")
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
