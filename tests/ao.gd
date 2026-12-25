extends SceneTree

const AO = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")

func _initialize() -> void:
	for level in [2, 4, 8]:
		if "--msaa=%d" % level in OS.get_cmdline_user_args():
			root.msaa_3d = {2: Viewport.MSAA_2X, 4: Viewport.MSAA_4X, 8: Viewport.MSAA_8X}[level]
	run.call_deferred()

func capture() -> Image:
	for i in 5:
		await RenderingServer.frame_post_draw
	return root.get_texture().get_image()

func patch(img: Image, u: float, v: float) -> float:
	var total := 0.0
	for x in range(-4, 5):
		for y in range(-4, 5):
			total += img.get_pixel(int(img.get_width() * u) + x, int(img.get_height() * v) + y).get_luminance()
	return total / 81.0

func run() -> void:
	var world := Node3D.new()
	root.add_child(world)
	var camera := Camera3D.new()
	world.add_child(camera)
	camera.position.z = 5
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 6
	var previous := Compositor.new()
	camera.compositor = previous
	var env := Environment.new()
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color.WHITE
	camera.environment = env
	var wall := MeshInstance3D.new()
	var base := BoxMesh.new()
	base.size = Vector3(6, 6, 0.2)
	wall.mesh = base
	wall.position.z = -0.1
	world.add_child(wall)
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.position = Vector3(0, 0.9, 0.5)
	world.add_child(box)
	var ao := AO.new()
	ao.scene_root = world
	ao.samples = 32
	ao.strength = 1.0
	ao.active = false
	camera.add_child(ao)
	if not ao.is_supported():
		print("SKIP no hardware ray queries")
		quit(2 if "--require-rt" in OS.get_cmdline_user_args() else 0)
		return
	var before := await capture()
	ao.active = true
	var after := await capture()
	ao.half_resolution = true
	ao.samples = 2
	DisplayServer.window_set_size(Vector2i(801, 801))
	var fast := await capture()
	if fast.get_size() != Vector2i(801, 801) or absf(patch(fast, 0.6, 0.35) - patch(after, 0.6, 0.35)) > 0.05:
		push_error("Half-resolution contact mismatch after odd-sized resize")
		quit(1)
		return
	DisplayServer.window_set_size(before.get_size())
	ao.half_resolution = false
	ao.samples = 32
	box.position.y = -0.9
	var moved := await capture()
	# Perspective camera with a rotated and translated world. Use a wider
	# contact patch to stay clear of the projecting box silhouette.
	world.rotation.y = 0.7
	world.position = Vector3(7, 2, -3)
	camera.projection = Camera3D.PROJECTION_PERSPECTIVE
	camera.fov = rad_to_deg(2.0 * atan(0.6))
	var perspective := await capture()
	ao.active = false
	var disabled := await capture()
	var delta_luma := patch(disabled, 0.62, 0.65) - patch(perspective, 0.62, 0.65)
	print("Perspective contact delta ", delta_luma)
	if delta_luma < 0.04:
		push_error("Perspective AO missing")
		quit(1)
		return
	ao.queue_free()
	var off := await capture()
	var near := patch(before, 0.6, 0.35)
	var contact := patch(after, 0.6, 0.35)
	var clear := patch(moved, 0.6, 0.35)
	var relocated := patch(moved, 0.6, 0.65)
	var restored := patch(off, 0.6, 0.65)
	print("AO luminance before/contact/clear/moved/off ", [near, contact, clear, relocated, restored])
	if camera.compositor != previous or near - contact < 0.04 or absf(clear - near) > 0.02 or restored - relocated < 0.04 or absf(restored - near) > 0.02:
		push_error("Contact shading or compositor restoration failed")
		quit(1)
		return
	camera.compositor = null
	var world_env := WorldEnvironment.new()
	world_env.compositor = previous
	world.add_child(world_env)
	var marker := CompositorEffect.new()
	previous.compositor_effects = [marker]
	var second := AO.new()
	second.scene_root = world
	camera.add_child(second)
	if not camera.compositor or not camera.compositor.compositor_effects.has(marker):
		push_error("World compositor effects were lost")
		quit(1)
		return
	second.queue_free()
	await process_frame
	await process_frame
	if camera.compositor != null or previous.compositor_effects.size() != 1:
		push_error("Removing AO changed the world compositor")
		quit(1)
		return
	print("PASS AO contact, movement, cleanup")
	quit()
