extends SceneTree

const AO = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")

func _initialize() -> void:
	for level in [2, 4, 8]:
		if "--msaa=%d" % level in OS.get_cmdline_user_args():
			root.msaa_3d = {2: Viewport.MSAA_2X, 4: Viewport.MSAA_4X, 8: Viewport.MSAA_8X}[level]
	run.call_deferred()

func capture(frames: int = 4) -> Image:
	for i in frames:
		await RenderingServer.frame_post_draw
	return root.get_texture().get_image()

# Coordinates in the six-unit orthographic view, origin at the center.
func luminance(image: Image, x: float, y: float) -> float:
	var size := image.get_size()
	var pixel := Vector2i(Vector2(size) * 0.5 + Vector2(x, -y) * size.y / 6.0)
	return image.get_pixelv(pixel).get_luminance()

func flicker(moving_sun: DirectionalLight3D = null) -> float:
	# Average absolute frame-to-frame difference in the penumbra.
	var previous := await capture(12)
	var total := 0.0
	for frame in 16:
		if moving_sun:
			moving_sun.rotation.y += 0.0001
		var image := await capture(1)
		for x in 16:
			for y in 16:
				var u := -1.65 + 0.02 * x
				var v := -0.24 + 0.03 * y
				total += absf(luminance(image, u, v) - luminance(previous, u, v))
		previous = image
	return total / 4096.0

func run() -> void:
	var world := Node3D.new()
	root.add_child(world)
	var camera := Camera3D.new()
	world.add_child(camera)
	camera.position.z = 5
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 6
	var env := Environment.new()
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color.WHITE
	camera.environment = env
	var wall := MeshInstance3D.new()
	var base := BoxMesh.new()
	base.size = Vector3(8, 8, 0.2)
	wall.mesh = base
	wall.position.z = -0.1
	world.add_child(wall)
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.position.z = 0.5
	world.add_child(box)
	var sun := DirectionalLight3D.new()
	sun.rotation.y = PI / 4
	sun.shadow_enabled = false
	world.add_child(sun)
	var ao := AO.new()
	ao.scene_root = world
	ao.half_resolution = "--half" in OS.get_cmdline_user_args()
	ao.sun = sun
	ao.strength = 0.0
	ao.sun_strength = 0.8
	ao.sun_samples = 1
	ao.sun_angle = 0.0
	ao.active = false
	camera.add_child(ao)
	if not ao.is_supported():
		print("SKIP no hardware ray queries")
		quit(2 if "--require-rt" in OS.get_cmdline_user_args() else 0)
		return
	var baseline := luminance(await capture(), -1, 0)
	ao.active = true
	var shaded := await capture()
	var shadow := luminance(shaded, -1, 0)
	print("Sun baseline / shadow ", [baseline, shadow])
	if baseline - shadow < 0.1 or absf(luminance(shaded, 1, 0) - baseline) > 0.02:
		fail("Sun-only shadow missing or on wrong side")
		return
	# An off-camera blocker should still cast onto the visible receiver.
	box.position = Vector3(3.8, 0, 2.5)
	var offscreen := await capture()
	if luminance(offscreen, 1.3, 0) > baseline - 0.1:
		fail("Offscreen blocker did not cast into the view")
		return
	ao.sun_distance = 1.0
	if absf(luminance(await capture(), 1.3, 0) - baseline) > 0.02:
		fail("Sun ray distance limit ignored")
		return
	ao.sun_distance = 100
	box.position = Vector3(0, 0, 0.5)
	await capture()
	box.position.y = 1.5
	var moved := await capture(2)
	if absf(luminance(moved, -1, 0) - baseline) > 0.02 or luminance(moved, -1, 1.5) > baseline - 0.1:
		fail("Moving blocker left stale history")
		return
	camera.position.x = 1
	var panned := await capture(3)
	if luminance(panned, -2, 1.5) > baseline - 0.1 or absf(luminance(panned, -0.25, 1.5) - baseline) > 0.02:
		fail("Camera pan did not shift the shadow")
		return
	sun.rotation.y = -PI / 4
	var turned := await capture(3)
	if luminance(turned, 0, 1.5) > baseline - 0.1 or absf(luminance(turned, -2, 1.5) - baseline) > 0.02:
		fail("Light direction or camera update failed")
		return
	root.scaling_3d_scale = 0.75
	var resized := await capture(5)
	if luminance(resized, 0, 1.5) > baseline - 0.1:
		fail("Shadow lost after render buffer resize")
		return
	sun.hide()
	var hidden := await capture()
	ao.active = false
	var disabled := await capture()
	if absf(luminance(hidden, 0, 1.5) - luminance(disabled, 0, 1.5)) > 0.02:
		fail("Hidden sun left a shadow behind")
		return
	ao.active = true
	sun.show()
	root.scaling_3d_scale = 1.0
	camera.position.x = 0
	box.position.y = 0
	sun.rotation.y = PI / 4
	ao.sun_angle = 8
	ao.history_weight = 0
	var raw := await flicker()
	ao.history_weight = 0.88
	var filtered := await flicker()
	print("Penumbra mean absolute luminance change, raw / temporal ", [raw, filtered])
	if raw < 0.001 or filtered > raw * 0.8:
		fail("Temporal resolve did not reduce stochastic flicker")
		return
	var drifting := await flicker(sun)
	print("Slowly moving sun, temporal ", drifting)
	if drifting > raw * 0.8:
		fail("Gradual light rotation discarded history")
		return
	# Keep the wall six units wide and exercise perspective depth at a large offset.
	camera.projection = Camera3D.PROJECTION_PERSPECTIVE
	camera.fov = rad_to_deg(2.0 * atan(0.6))
	world.position = Vector3(10000, 100, -10000)
	ao.history_weight = 0
	var perspective_raw := await flicker()
	ao.history_weight = 0.88
	var perspective_filtered := await flicker()
	print("Perspective raw / temporal at 10 km ", [perspective_raw, perspective_filtered])
	if perspective_raw < 0.001 or perspective_filtered > perspective_raw * 0.8:
		fail("Perspective temporal filtering failed at world offset")
		return
	ao.temporal = false
	var stationary := await flicker()
	if stationary > 0.0001:
		fail("Temporal off should freeze stochastic sampling")
		return
	print("PASS sunlight, movement, camera, temporal filtering and toggle")
	quit()

func fail(message: String) -> void:
	push_error(message)
	quit(1)
