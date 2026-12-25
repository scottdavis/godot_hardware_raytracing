extends SceneTree

# Whole-frame wall time. Run standalone, on an idle desktop, with a release DLL.
func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	change_scene_to_file("res://ao_demo.tscn")
	await scene_changed
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	var demo := current_scene
	demo.get_node("HudLayer").visible = false
	demo.set("_motion_paused", true)
	var caldera: Node = demo.get("_caldera")
	var env: Environment = demo.get_node("WorldEnvironment").environment
	var ao: Node = demo.get("_ao")
	if not ao or not ao.call("is_supported"):
		quit(2)
		return
	ao.gi_strength = 0
	ao.sun_strength = 0
	env.ssao_radius = ao.radius
	print("Output ", root.size, " scale ", root.scaling_3d_scale, " AO radius ", ao.radius,
		" SSAO quality ", ProjectSettings.get_setting("rendering/environment/ssao/quality"))
	var results := {}
	var modes := ["off", "ssao", "full8", "half8", "half2"]
	for mode: String in modes:
		results[mode] = PackedFloat64Array()
	for repetition in 3:
		for mode: String in modes:
			ao.half_resolution = mode.begins_with("half")
			ao.active = mode.begins_with("half") or mode.begins_with("full")
			ao.samples = 2 if mode == "half2" else 8
			env.ssao_enabled = mode == "ssao"
			for j in 45:
				caldera.call("animate", j / 60.0)
				await RenderingServer.frame_post_draw
			var start := Time.get_ticks_usec()
			for j in 180:
				caldera.call("animate", (45 + j) / 60.0)
				await RenderingServer.frame_post_draw
			var ms := (Time.get_ticks_usec() - start) / 180000.0
			results[mode].append(ms)
		modes.reverse()
		if repetition == 1:
			modes.push_back(modes.pop_front())
	for mode: String in results:
		var times: PackedFloat64Array = results[mode]
		times.sort()
		print(mode, " median ms ", times[1], " all ", times)
	quit()
