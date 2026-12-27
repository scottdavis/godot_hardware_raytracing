class_name RayTracedAO
extends Node

## Attach to a Camera3D and choose the subtree containing opaque occluders.
@export var scene_root: Node3D
@export var active := true
## Trace and denoise one sample site per 2x2 pixels, then reconstruct at full resolution.
@export var half_resolution := false
@export_range(0.05, 10.0) var radius := 1.5
@export_range(0.0, 1.0) var strength := 0.85
@export_range(0.001, 0.1) var bias := 0.012
@export_range(1, 32) var samples := 8

@export_group("Sunlight")
## Keep raster shadows for contact mode and non-RT devices.
## Disable them when replacing long shadows with the full sun pass.
@export var sun: DirectionalLight3D
@export_range(0.0, 1.0) var sun_strength := 0.62
## Angular radius in degrees. Zero produces a hard shadow.
@export_range(0.0, 10.0) var sun_angle := 1.5
@export_range(0.1, 1000.0) var sun_distance := 100.0
@export_range(1, 8) var sun_samples := 2
@export_group("Contact Shadows")
## Use short rays in place of the full sun pass. Keep the light's raster shadows.
@export var contact_shadows := false
@export_range(0.05, 3.0, 0.05) var contact_distance := 0.8
@export_range(0.0, 1.0) var contact_strength := 0.35
@export_range(0.0, 5.0) var contact_angle := 1.0
@export_range(1, 8) var contact_samples := 2
## Supplement geometry rays with visible depth from cutout leaves, particles and MultiMesh.
@export var vegetation_contacts := true

@export_group("Diffuse GI")
## Single-bounce rays sample opaque scene color at visible hit points.
@export_range(0.0, 4.0) var gi_strength := 0.0
@export_range(0.1, 100.0) var gi_distance := 6.0
@export_range(1, 16) var gi_samples := 3
@export_group("Reflections")
## One mirror ray per smooth pixel.
@export_range(0.0, 1.0) var reflection_strength := 0.0
@export_range(0.1, 100.0) var reflection_distance := 24.0
@export_range(0.01, 1.0) var reflection_max_roughness := 0.55
## Use approximate material color for hits outside the camera or hidden by geometry.
## For textured meshes, set rt_reflection_color metadata to a linear HDR Color.
@export var offscreen_reflections := true
## Fraction of linear albedo reflected by shaded off-screen surfaces. Set to zero in darkness.
@export_range(0.0, 1.0) var offscreen_ambient := 0.18
## Optional host-supplied linear lighting for per-hit shaded reflected characters.
## When alpha == 0, derived automatically from `sun` and `offscreen_ambient`.
var reflection_sun_direction := Vector3.ZERO
var reflection_sun_color := Color(0.0, 0.0, 0.0, 0.0)
var reflection_sky_ambient := Color(0.0, 0.0, 0.0, 0.0)
var reflection_ground_ambient := Color(0.0, 0.0, 0.0, 0.0)
## Specular sky IBL multiplier for metallic reflected hits (0 = default 1.0).
var reflection_spec_ibl_scale := 0.0
## Packed local point lights for reflected hit shading: up to 4 lights, 8 floats each
## (pos.x, pos.y, pos.z, range, linear_r, linear_g, linear_b, attenuation).
var reflection_point_lights := PackedFloat32Array()
@export_group("Transparency")
## Trace transmissive glass and water surfaces with bounded attenuation and tinting.
## Opaque-only scenes stay on the hardware opaque fast path automatically.
@export var transparent_rays := true
## Maximum distinct transmissive surfaces traversed per ray before treating further layers as opaque.
@export_range(1, 4) var max_transmissive_hits := 4
@export_group("Denoising")
@export var temporal := true
@export_range(0.0, 0.95) var history_weight := 0.85

const Effect = preload("res://addons/hardware_raytracing/ao_effect.gd")
var _last_msaa := -1
var _warned_materials := false
var _geometry: RefCounted
var _effect: Effect
var _camera: Camera3D
var _previous: Compositor
var _attached: Compositor

# An open editor can retain an older native library after an update. Avoid
# resolving native class names at parse time so the scene can explain why.
func support_message() -> String:
	if not ClassDB.class_exists(&"RtGeometry") or not ClassDB.can_instantiate(&"RtGeometry"):
		return "Rust extension unavailable. Build the plugin and restart Godot."
	if not ClassDB.class_exists(&"RtFrame") or not ClassDB.class_exists(&"RtRenderScene") \
			or not ClassDB.can_instantiate(&"RtRenderScene") \
			or not ClassDB.class_has_method(&"RtGeometry", &"snapshot") \
			or not ClassDB.class_has_method(&"RtRenderScene", &"update_scene"):
		return "Older Rust extension loaded. Restart Godot. If this persists, rebuild the plugin."
	if not _geometry:
		_geometry = ClassDB.instantiate(&"RtGeometry") as RefCounted
	if RenderingServer.get_current_rendering_method() != "forward_plus" or not _geometry.call(&"is_supported"):
		return "Use Vulkan Forward+ on a GPU with hardware ray queries."
	return ""

func is_supported() -> bool:
	return support_message().is_empty()

func _ready() -> void:
	_camera = get_parent() as Camera3D
	var reason := support_message()
	if not _camera or not reason.is_empty():
		if not reason.is_empty() and DisplayServer.get_name() != "headless":
			push_warning(reason)
		set_process(false)
		return
	set_process(true)
	_previous = _camera.compositor
	var source := _previous
	if source == null:
		# World3D does not expose the active compositor. Preserve effects from
		# the WorldEnvironment in this viewport, when this node is attached.
		for node in get_tree().root.find_children("*", "WorldEnvironment", true, false):
			var environment := node as WorldEnvironment
			if environment.get_viewport().find_world_3d() == _camera.get_world_3d() and environment.compositor:
				source = environment.compositor
				break
	_attached = Compositor.new()
	var effects: Array[CompositorEffect] = []
	if source:
		effects.assign(source.compositor_effects)
	_effect = Effect.new()
	_last_msaa = -1
	_update_stage()
	effects.append(_effect)
	_attached.compositor_effects = effects
	_camera.compositor = _attached
	process_priority = 100
	_process(0.0)

# Forward+ resolves MSAA color again after transparency, overwriting changes
# to the earlier resolved image. Leave non-MSAA scenes on opaque color.
func _update_stage() -> void:
	var msaa := get_viewport().msaa_3d
	if msaa == _last_msaa:
		return
	_last_msaa = msaa
	if msaa == Viewport.MSAA_DISABLED:
		_effect.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_OPAQUE
	else:
		_effect.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	RenderingServer.call_on_render_thread(_effect.reset_history)

func _process(_delta: float) -> void:
	_update_stage()
	var light := Vector4.ZERO
	if is_instance_valid(sun) and sun.is_inside_tree() and sun.is_visible_in_tree() and sun.light_energy > 0:
		var direction := sun.global_basis.z.normalized()
		light = Vector4(direction.x, direction.y, direction.z, clampf(contact_strength if contact_shadows else sun_strength, 0, 1))
	var running := active and (strength > 0.0 or light.w > 0.0 or gi_strength > 0.0 or reflection_strength > 0.0) and is_instance_valid(scene_root) and scene_root.is_inside_tree()
	if not running and _effect.enabled:
		_geometry.call(&"clear_cache")
		RenderingServer.call_on_render_thread(_effect.invalidate)
	_effect.enabled = running
	if running:
		var frame: RefCounted
		if offscreen_reflections and reflection_strength > 0.0:
			if _geometry.has_method(&"snapshot_with_materials"):
				frame = _geometry.call(&"snapshot_with_materials", scene_root, offscreen_ambient)
			elif not _warned_materials:
				push_warning("Off-screen reflections require the updated native library. Rebuild and restart Godot.")
				_warned_materials = true
		if not frame:
			frame = _geometry.call(&"snapshot", scene_root)
		var params := Vector4(maxf(radius, 0.05), clampf(strength, 0, 1), maxf(0.001, bias), clampi(samples, 1, 32))
		var settings := Vector4(tan(deg_to_rad(clampf(sun_angle, 0, 10))), maxf(0.1, sun_distance), clampi(sun_samples, 1, 8), 0)
		var contact := Vector4.ZERO
		if contact_shadows:
			settings = Vector4(tan(deg_to_rad(clampf(contact_angle, 0, 5))), clampf(contact_distance, 0.05, 3.0), clampi(contact_samples, 1, 8), 0)
			contact = Vector4(1.0, 1.0 if vegetation_contacts else 0.0, 0.0, 0.0)
		var weight := clampf(history_weight, 0, 0.95) if temporal else -1.0
		var gi := Vector4(clampf(gi_strength, 0, 4), maxf(gi_distance, 0.1), clampi(gi_samples, 1, 16), 2 if half_resolution else 1)
		var reflections := Vector4(clampf(reflection_strength, 0, 1), maxf(0.1, reflection_distance),
			clampf(reflection_max_roughness, 0.01, 1.0), 0)
		var transparency := Vector4(1.0 if transparent_rays else 0.0, clampi(max_transmissive_hits, 1, 4), 0.0, 0.0)
		var refl_lighting := _pack_reflection_lighting()
		RenderingServer.call_on_render_thread(_effect.receive.bind(frame, params, light, settings, gi, reflections, weight, Engine.get_process_frames(), transparency, refl_lighting, contact))

func _pack_reflection_lighting() -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(48)
	var sdir := reflection_sun_direction
	var scol := reflection_sun_color
	var sun_on := scol.a > 0.5
	if not sun_on and is_instance_valid(sun) and sun.is_inside_tree() and sun.is_visible_in_tree() and sun.light_energy > 0.001 and not sun.light_negative:
		sdir = sun.global_basis.z.normalized()
		var lc := sun.light_color.srgb_to_linear()
		scol = Color(lc.r * sun.light_energy, lc.g * sun.light_energy, lc.b * sun.light_energy, 1.0)
		sun_on = true
	if sun_on and sdir.length_squared() > 1e-6:
		sdir = sdir.normalized()
		out[0] = sdir.x
		out[1] = sdir.y
		out[2] = sdir.z
		out[3] = 1.0
		out[4] = maxf(scol.r, 0.0)
		out[5] = maxf(scol.g, 0.0)
		out[6] = maxf(scol.b, 0.0)
	var sky_a := reflection_sky_ambient
	var gnd_a := reflection_ground_ambient
	var ibl_on := false
	if sky_a.a > 0.5:
		ibl_on = sky_a.r > 0.0001 or sky_a.g > 0.0001 or sky_a.b > 0.0001
	else:
		var amb := clampf(offscreen_ambient, 0.0, 1.0)
		sky_a = Color(amb, amb, amb, 1.0)
		gnd_a = Color(amb * 0.65, amb * 0.65, amb * 0.65, 1.0)
		ibl_on = amb > 0.0001
	if gnd_a.a <= 0.5:
		gnd_a = Color(sky_a.r * 0.55, sky_a.g * 0.55, sky_a.b * 0.55, 1.0)
	out[8] = maxf(sky_a.r, 0.0)
	out[9] = maxf(sky_a.g, 0.0)
	out[10] = maxf(sky_a.b, 0.0)
	out[11] = 1.0 if ibl_on else 0.0
	out[12] = maxf(gnd_a.r, 0.0)
	out[13] = maxf(gnd_a.g, 0.0)
	out[14] = maxf(gnd_a.b, 0.0)
	out[15] = clampf(reflection_spec_ibl_scale, 0.0, 3.0) if ibl_on else 0.0
	var pt_count := mini(reflection_point_lights.size() >> 3, 4)
	out[7] = float(pt_count)
	for i in pt_count:
		var src := i * 8
		var pos_dst := 16 + i * 4
		var col_dst := 32 + i * 4
		out[pos_dst + 0] = reflection_point_lights[src + 0]
		out[pos_dst + 1] = reflection_point_lights[src + 1]
		out[pos_dst + 2] = reflection_point_lights[src + 2]
		out[pos_dst + 3] = reflection_point_lights[src + 3]
		out[col_dst + 0] = reflection_point_lights[src + 4]
		out[col_dst + 1] = reflection_point_lights[src + 5]
		out[col_dst + 2] = reflection_point_lights[src + 6]
		out[col_dst + 3] = reflection_point_lights[src + 7]
	return out

# Bind the resource itself so a queued render-thread call keeps it alive.
static func _release_effect(effect: Effect) -> void:
	effect.release()

func _exit_tree() -> void:
	if _effect:
		_effect.enabled = false
		if is_instance_valid(_camera) and _camera.compositor == _attached:
			_camera.compositor = _previous
		RenderingServer.call_on_render_thread(_release_effect.bind(_effect))
		_effect = null
		_attached = null
		_previous = null
	_geometry = null
	request_ready()
