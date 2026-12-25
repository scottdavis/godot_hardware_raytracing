class_name RayTracedAO
extends Node

## Attach to a Camera3D and choose the subtree containing opaque occluders.
@export var scene_root: Node3D
@export var active := true
@export_range(0.05, 10.0) var radius := 1.5
@export_range(0.0, 1.0) var strength := 0.85
@export_range(0.001, 0.1) var bias := 0.012
@export_range(1, 32) var samples := 8

const Effect = preload("res://addons/hardware_raytracing/ao_effect.gd")
var _geometry := RtGeometry.new()
var _effect: Effect
var _camera: Camera3D
var _previous: Compositor
var _attached: Compositor

func is_supported() -> bool:
	return RenderingServer.get_current_rendering_method() == "forward_plus" and _geometry.is_supported()

func _ready() -> void:
	_camera = get_parent() as Camera3D
	if not _camera or not is_supported():
		set_process(false)
		return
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
	effects.append(_effect)
	_attached.compositor_effects = effects
	_camera.compositor = _attached
	process_priority = 100
	_process(0.0)

func _process(_delta: float) -> void:
	var running := active and strength > 0.0 and is_instance_valid(scene_root) and scene_root.is_inside_tree()
	_effect.enabled = running
	if running:
		var frame := _geometry.snapshot(scene_root)
		var params := Vector4(maxf(radius, 0.05), clampf(strength, 0, 1), maxf(0.001, bias), clampi(samples, 1, 32))
		RenderingServer.call_on_render_thread(_effect.receive.bind(frame, params))

func _exit_tree() -> void:
	if _effect:
		_effect.enabled = false
		if is_instance_valid(_camera) and _camera.compositor == _attached:
			_camera.compositor = _previous
		RenderingServer.call_on_render_thread(_effect.release)
		_effect = null
		_attached = null
		_previous = null
	_geometry.clear_cache()
	request_ready()
