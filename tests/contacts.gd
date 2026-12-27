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
	ao.contact_shadows = true
	ao.contact_angle = 0
	ao.contact_strength = 0.8
	ao.contact_distance = 1.5
	ao.vegetation_contacts = false
	var baseline := luminance(await capture(), -1, 0)
	ao.active = true
	var dark := luminance(await capture(), -1, 0)
	ao.contact_distance = 0.25
	var short := luminance(await capture(), -1, 0)
	print("Contact baseline / hit / beyond reach ", [baseline, dark, short])
	if dark > baseline - 0.1 or absf(short - baseline) > 0.03:
		fail("Contact ray range")
		return

	# A MultiMesh is absent from the hardware scene. The two strips of
	# this cutout should cast onto the wall, with a bright gap between.
	box.hide()
	var shader := Shader.new()
	shader.code = """shader_type spatial;
void fragment() {
	ALPHA = step(0.15, abs(UV.y - 0.5));
	ALPHA_SCISSOR_THRESHOLD = 0.5;
}"""
	var mat := ShaderMaterial.new()
	mat.shader = shader
	var quad := QuadMesh.new()
	quad.size = Vector2(0.3, 1.5)
	quad.material = mat
	var plant := MultiMeshInstance3D.new()
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = quad
	mm.instance_count = 1
	mm.set_instance_transform(0, Transform3D(Basis.IDENTITY, Vector3(0, 0, 0.45)))
	plant.multimesh = mm
	world.add_child(plant)
	ao.contact_distance = 1.0
	var off := luminance(await capture(), -0.45, 0.4)
	ao.vegetation_contacts = true
	var result := await capture(12)
	var leaf := luminance(result, -0.45, 0.4)
	var gap := luminance(result, -0.45, 0)
	print("Plant off / leaf / gap ", [off, leaf, gap])
	if leaf > off - 0.08 or absf(gap - off) > 0.04:
		fail("Vegetation depth or alpha gap")
		return
	plant.hide()
	var grass := GPUParticles3D.new()
	grass.emitting = false
	grass.amount = 1
	grass.lifetime = 60.0
	grass.draw_pass_1 = quad
	var process_mat := ParticleProcessMaterial.new()
	process_mat.gravity = Vector3.ZERO
	grass.process_material = process_mat
	world.add_child(grass)
	await capture()
	grass.emit_particle(Transform3D(Basis.IDENTITY, Vector3(0, 0, 0.45)), Vector3.ZERO, Color.WHITE, Color(), GPUParticles3D.EMIT_FLAG_POSITION)
	result = await capture(16)
	leaf = luminance(result, -0.45, 0.4)
	gap = luminance(result, -0.45, 0)
	print("Particle leaf / gap ", [leaf, gap])
	if leaf > off - 0.08 or absf(gap - off) > 0.04:
		fail("GPU particle depth or alpha gap")
		return
	print("PASS contact range, cutout MultiMesh and GPU particles")
	quit()

func fail(message: String) -> void:
	push_error(message)
	quit(1)
