extends CompositorEffect

# All mutable GPU state and frame handoffs live on the rendering thread.
var _frame: RefCounted
var _params: Vector4
var _scene: RefCounted
var _shader := RID()
var _pipeline := RID()
var _resolve_shader := RID()
var _resolve_pipeline := RID()
var _up_failed := false
var _up_shader := RID()
var _up_pipeline := RID()
var _sampler := RID()
var _reflections := Vector4.ZERO
var _material_buffer := RID()
var _material_capacity := 0
var _uploaded_materials := PackedFloat32Array()
var _transmission_buffer := RID()
var _transmission_capacity := 0
var _uploaded_transmissions := PackedFloat32Array()
var _surface_buffer := RID()
var _surface_capacity := 0
var _uploaded_surfaces := PackedFloat32Array()
var _hit_instances_buffer := RID()
var _hit_instances_capacity := 0
var _hit_indices_buffer := RID()
var _hit_indices_capacity := 0
var _hit_vertices_buffer := RID()
var _hit_vertices_capacity := 0
var _uploaded_hit_topo := 0
var _uploaded_hit_verts := 0
var _refl_lighting := PackedFloat32Array()
var _transparency := Vector4(1.0, 4.0, 0.0, 0.0)
var _reflection_failed := false
var _reflection_shaders: Array[RID] = []
var _reflection_pipelines: Array[RID] = []
var _gi := Vector4.ZERO
var _contact := Vector4.ZERO
var _sun := Vector4.ZERO
var _settings := Vector4.ZERO
var _light_buffer := RID()
var _weight := -1.0
var _sequence := 0
var _history: Array[RID] = []
var _size := Vector2i.ZERO
var _previous_light := Vector3.ZERO
var _previous_projection := Projection()
var _previous_camera := Transform3D.IDENTITY
var _stamp := -1
var _valid := false
var _last_frame := -1
var _failed := false

# Load resources on the main thread before the compositor starts rendering.
var _trace_file: RDShaderFile = load("res://addons/hardware_raytracing/ao.glsl")
var _resolve_file: RDShaderFile = load("res://addons/hardware_raytracing/ao_resolve.glsl")
var _upsample_file: RDShaderFile = load("res://addons/hardware_raytracing/ao_upsample.glsl")
var _reflection_files: Array[RDShaderFile] = [
	load("res://addons/hardware_raytracing/reflections.glsl"),
	load("res://addons/hardware_raytracing/reflection_apply.glsl"),
]

func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_OPAQUE
	needs_normal_roughness = true
	access_resolved_color = true
	access_resolved_depth = true

func receive(frame: RefCounted, params: Vector4, light: Vector4, settings: Vector4, gi: Vector4, reflections: Vector4, weight: float, stamp: int, transparency: Vector4 = Vector4(1.0, 4.0, 0.0, 0.0), refl_lighting: PackedFloat32Array = PackedFloat32Array(), contact: Vector4 = Vector4.ZERO) -> void:
	_stamp = stamp
	if (_params.y > 0) != (params.y > 0) or (_sun.w > 0) != (light.w > 0) or (_weight > 0) != (weight > 0):
		_valid = false
	if (_gi.x > 0) != (gi.x > 0) or _gi.w != gi.w:
		_valid = false
	if (_transparency.x > 0) != (transparency.x > 0) or _transparency.y != transparency.y:
		_valid = false
	if _contact != contact or (contact.x > 0 and (_settings != settings or _sun.w != light.w)):
		_valid = false
	_contact = contact
	_gi = gi
	_reflections = reflections
	_transparency = transparency
	_refl_lighting = refl_lighting
	_sun = light
	_settings = settings
	_weight = weight
	_frame = frame
	_params = params

func reset_history() -> void:
	_valid = false

func invalidate() -> void:
	_frame = null
	_scene = null
	var rd := RenderingServer.get_rendering_device()
	_free_history(rd)
	_free_materials(rd)
	_free_transmissions(rd)
	_free_surfaces(rd)
	_free_hit_buffers(rd)

func _free_history(rd: RenderingDevice) -> void:
	_valid = false
	for texture in _history:
		if rd.texture_is_valid(texture):
			rd.free_rid(texture)
	_history.clear()

func _ensure_history(rd: RenderingDevice, size: Vector2i) -> bool:
	if _history.size() == 4 and size == _size:
		return true
	_free_history(rd)
	_size = size
	var format := RDTextureFormat.new()
	format.width = size.x
	format.height = size.y
	format.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	for i in 4:
		var texture := rd.texture_create(format, RDTextureView.new())
		if not rd.texture_is_valid(texture):
			_free_history(rd)
			return false
		_history.append(texture)
	return true

func release() -> void:
	_frame = null
	_scene = null
	var rd := RenderingServer.get_rendering_device()
	if rd:
		_free_history(rd)
		_free_materials(rd)
		_free_transmissions(rd)
		_free_surfaces(rd)
		_free_hit_buffers(rd)
		for rid: RID in _reflection_pipelines + _reflection_shaders:
			rd.free_rid(rid)
		_reflection_pipelines.clear()
		_reflection_shaders.clear()
		for rid: RID in [_up_pipeline, _up_shader, _light_buffer, _pipeline, _resolve_pipeline, _shader, _resolve_shader, _sampler]:
			if rid.is_valid():
				rd.free_rid(rid)
	_up_shader = RID()
	_up_pipeline = RID()
	_light_buffer = RID()
	_resolve_shader = RID()
	_resolve_pipeline = RID()
	_pipeline = RID()
	_shader = RID()
	_sampler = RID()

func _prepare(rd: RenderingDevice) -> bool:
	var file := _trace_file
	if not file:
		return false
	var spirv := file.get_spirv()
	if not spirv or not spirv.compile_error_compute.is_empty():
		return false
	_shader = rd.shader_create_from_spirv(spirv)
	if not _shader.is_valid():
		return false
	_pipeline = rd.compute_pipeline_create(_shader)
	var resolve := _resolve_file
	if not resolve:
		return false
	var resolve_spirv := resolve.get_spirv()
	if not resolve_spirv or not resolve_spirv.compile_error_compute.is_empty():
		return false
	_resolve_shader = rd.shader_create_from_spirv(resolve_spirv)
	if not _resolve_shader.is_valid():
		return false
	_resolve_pipeline = rd.compute_pipeline_create(_resolve_shader)
	if not _resolve_pipeline.is_valid():
		return false
	_sampler = rd.sampler_create(RDSamplerState.new())
	_light_buffer = rd.uniform_buffer_create(352)
	return _pipeline.is_valid() and _sampler.is_valid() and _light_buffer.is_valid()

func _uniform(binding: int, kind: RenderingDevice.UniformType, rid: RID) -> RDUniform:
	var u := RDUniform.new()
	u.binding = binding
	u.uniform_type = kind
	if kind == RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE:
		u.add_id(_sampler)
	u.add_id(rid)
	return u

func _free_materials(rd: RenderingDevice) -> void:
	if _material_buffer.is_valid():
		rd.free_rid(_material_buffer)
	_material_buffer = RID()
	_material_capacity = 0
	_uploaded_materials = PackedFloat32Array()

func _free_transmissions(rd: RenderingDevice) -> void:
	if _transmission_buffer.is_valid():
		rd.free_rid(_transmission_buffer)
	_transmission_buffer = RID()
	_transmission_capacity = 0
	_uploaded_transmissions = PackedFloat32Array()

func _free_surfaces(rd: RenderingDevice) -> void:
	if _surface_buffer.is_valid():
		rd.free_rid(_surface_buffer)
	_surface_buffer = RID()
	_surface_capacity = 0
	_uploaded_surfaces = PackedFloat32Array()

func _free_hit_buffers(rd: RenderingDevice) -> void:
	if _hit_instances_buffer.is_valid():
		rd.free_rid(_hit_instances_buffer)
	if _hit_indices_buffer.is_valid():
		rd.free_rid(_hit_indices_buffer)
	if _hit_vertices_buffer.is_valid():
		rd.free_rid(_hit_vertices_buffer)
	_hit_instances_buffer = RID()
	_hit_instances_capacity = 0
	_hit_indices_buffer = RID()
	_hit_indices_capacity = 0
	_hit_vertices_buffer = RID()
	_hit_vertices_capacity = 0
	_uploaded_hit_topo = 0
	_uploaded_hit_verts = 0

func _sync_hit_buffers(rd: RenderingDevice) -> int:
	var has_hit := _frame.has_method(&"has_hit_attributes") and bool(_frame.call(&"has_hit_attributes"))
	if not has_hit:
		if not _hit_instances_buffer.is_valid():
			_hit_instances_capacity = 16
			_hit_instances_buffer = rd.storage_buffer_create(16)
		if not _hit_indices_buffer.is_valid():
			_hit_indices_capacity = 16
			_hit_indices_buffer = rd.storage_buffer_create(16)
		if not _hit_vertices_buffer.is_valid():
			_hit_vertices_capacity = 16
			_hit_vertices_buffer = rd.storage_buffer_create(16)
		_uploaded_hit_topo = 0
		_uploaded_hit_verts = 0
		return 0

	var topo_ver: int = int(_frame.call(&"hit_topology_version"))
	var verts_ver: int = int(_frame.call(&"hit_vertices_version"))
	var inst_bytes: PackedByteArray = _frame.call(&"hit_instances")
	var inst_count := inst_bytes.size() >> 4
	if inst_count <= 0:
		return 0

	if not _hit_instances_buffer.is_valid() or inst_bytes.size() > _hit_instances_capacity:
		if _hit_instances_buffer.is_valid():
			rd.free_rid(_hit_instances_buffer)
		_hit_instances_capacity = nearest_po2(maxi(16, inst_bytes.size()))
		_hit_instances_buffer = rd.storage_buffer_create(_hit_instances_capacity)
		_uploaded_hit_topo = 0
		if not _hit_instances_buffer.is_valid():
			return 0

	if topo_ver != _uploaded_hit_topo or not _hit_indices_buffer.is_valid():
		var idx_bytes: PackedByteArray = _frame.call(&"hit_indices")
		if idx_bytes.is_empty():
			return 0
		if not _hit_indices_buffer.is_valid() or idx_bytes.size() > _hit_indices_capacity:
			if _hit_indices_buffer.is_valid():
				rd.free_rid(_hit_indices_buffer)
			_hit_indices_capacity = nearest_po2(maxi(16, idx_bytes.size()))
			_hit_indices_buffer = rd.storage_buffer_create(_hit_indices_capacity)
			if not _hit_indices_buffer.is_valid():
				return 0
		if rd.buffer_update(_hit_instances_buffer, 0, inst_bytes.size(), inst_bytes) != OK:
			_uploaded_hit_topo = 0
			return 0
		if rd.buffer_update(_hit_indices_buffer, 0, idx_bytes.size(), idx_bytes) != OK:
			_uploaded_hit_topo = 0
			return 0
		_uploaded_hit_topo = topo_ver

	if verts_ver != _uploaded_hit_verts or not _hit_vertices_buffer.is_valid():
		var vert_bytes: PackedByteArray = _frame.call(&"hit_vertices")
		if vert_bytes.is_empty():
			return 0
		if not _hit_vertices_buffer.is_valid() or vert_bytes.size() > _hit_vertices_capacity:
			if _hit_vertices_buffer.is_valid():
				rd.free_rid(_hit_vertices_buffer)
			_hit_vertices_capacity = nearest_po2(maxi(16, vert_bytes.size()))
			_hit_vertices_buffer = rd.storage_buffer_create(_hit_vertices_capacity)
			if not _hit_vertices_buffer.is_valid():
				return 0
		if rd.buffer_update(_hit_vertices_buffer, 0, vert_bytes.size(), vert_bytes) != OK:
			_uploaded_hit_verts = 0
			return 0
		_uploaded_hit_verts = verts_ver

	return inst_count

# Always maintain a valid storage buffer descriptor for the reflection shader.
# Returns 0 when the scene has no metallic instances, keeping the dielectric fast path.
func _sync_surfaces(rd: RenderingDevice) -> int:
	var data := PackedFloat32Array()
	if _frame.has_method(&"has_metallic") and _frame.call(&"has_metallic") and _frame.has_method(&"surface_materials"):
		data = _frame.call(&"surface_materials")
	var count := data.size() >> 2
	if not _surface_buffer.is_valid() or count > _surface_capacity:
		_free_surfaces(rd)
		_surface_capacity = nearest_po2(maxi(1, count))
		_surface_buffer = rd.storage_buffer_create(16 * _surface_capacity)
		if not _surface_buffer.is_valid():
			push_warning("Could not allocate surface materials. Falling back to dielectric reflections.")
			return 0
	if count > 0 and data != _uploaded_surfaces:
		if rd.buffer_update(_surface_buffer, 0, count * 16, data.to_byte_array()) != OK:
			_uploaded_surfaces = PackedFloat32Array()
			return 0
		_uploaded_surfaces = data
	return count

# Always maintain a valid storage buffer descriptor for the compute shaders.
# Returns 0 when transparency is disabled or the scene is opaque-only, letting
# shaders stay on the hardware opaque fast path with no upload cost.
func _sync_transmissions(rd: RenderingDevice) -> int:
	var data := PackedFloat32Array()
	if _transparency.x > 0.5 and _frame.has_method(&"has_transmissive") and _frame.call(&"has_transmissive") and _frame.has_method(&"transmission_materials"):
		data = _frame.call(&"transmission_materials")
	var count := data.size() >> 2
	if not _transmission_buffer.is_valid() or count > _transmission_capacity:
		_free_transmissions(rd)
		_transmission_capacity = nearest_po2(maxi(1, count))
		_transmission_buffer = rd.storage_buffer_create(16 * _transmission_capacity)
		if not _transmission_buffer.is_valid():
			push_warning("Could not allocate transmission materials. Falling back to opaque rays.")
			return 0
	if count > 0 and data != _uploaded_transmissions:
		if rd.buffer_update(_transmission_buffer, 0, count * 16, data.to_byte_array()) != OK:
			_uploaded_transmissions = PackedFloat32Array()
			return 0
		_uploaded_transmissions = data
	return count

# The shader indexes by TLAS instance order. The count excludes capacity padding.
# A zero count still requires a valid descriptor for visible-only reflections.
func _sync_materials(rd: RenderingDevice) -> int:
	var colors := PackedFloat32Array()
	if _frame.has_method(&"reflection_materials"):
		colors = _frame.call(&"reflection_materials")
	var count := colors.size() >> 2
	if not _material_buffer.is_valid() or count > _material_capacity:
		_free_materials(rd)
		_material_capacity = nearest_po2(maxi(1, count))
		_material_buffer = rd.storage_buffer_create(16 * _material_capacity)
		if not _material_buffer.is_valid():
			push_warning("Could not allocate reflection materials. Reflections disabled for this effect.")
			_reflection_failed = true
			return 0
	if count > 0 and colors != _uploaded_materials:
		if rd.buffer_update(_material_buffer, 0, count * 16, colors.to_byte_array()) != OK:
			_uploaded_materials = PackedFloat32Array()
			return 0
		_uploaded_materials = colors
	return count

func _prepare_reflections(rd: RenderingDevice) -> bool:
	for file in _reflection_files:
		var spirv := file.get_spirv() if file else null
		if not spirv or not spirv.compile_error_compute.is_empty():
			return false
		var shader := rd.shader_create_from_spirv(spirv)
		if not shader.is_valid():
			return false
		_reflection_shaders.append(shader)
		var pipeline := rd.compute_pipeline_create(shader)
		if not pipeline.is_valid():
			return false
		_reflection_pipelines.append(pipeline)
	return true

# Trace against the finished opaque lighting before changing any color pixels.
func _reflect(rd: RenderingDevice, full: Vector2i, inputs: Array[RDUniform], values: PackedFloat32Array) -> void:
	if _reflection_failed:
		return
	if _reflection_pipelines.is_empty() and not _prepare_reflections(rd):
		_reflection_failed = true
		push_warning("Unable to initialize ray-traced reflections")
		return
	var apply: Array[RDUniform] = [
		_uniform(0, RenderingDevice.UNIFORM_TYPE_IMAGE, inputs[1].get_ids()[0]),
		_uniform(1, RenderingDevice.UNIFORM_TYPE_IMAGE, inputs[5].get_ids()[0]),
	]
	var sets: Array[RID] = [UniformSetCacheRD.get_cache(_reflection_shaders[0], 0, inputs),
		UniformSetCacheRD.get_cache(_reflection_shaders[1], 0, apply)]
	for binding in sets:
		if not binding.is_valid() or not rd.uniform_set_is_valid(binding):
			return
	for i in 2:
		var list := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(list, _reflection_pipelines[i])
		rd.compute_list_bind_uniform_set(list, sets[i], 0)
		if i == 0:
			rd.compute_list_set_push_constant(list, values.to_byte_array(), 128)
		rd.compute_list_dispatch(list, ceili(full.x / 8.0), ceili(full.y / 8.0), 1)
		rd.compute_list_end()

func _scratch_texture(rd: RenderingDevice, buffers: RenderSceneBuffersRD, size: Vector2i, half_res: bool) -> RID:
	var target := &"half_lighting" if half_res else &"lighting"
	if not buffers.has_texture(&"hardware_rt", target):
		var usage := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		buffers.create_texture(&"hardware_rt", target, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
			usage, RenderingDevice.TEXTURE_SAMPLES_1, size, 1, 1, true, false)
	var visibility := buffers.get_texture(&"hardware_rt", target)
	if not rd.texture_is_valid(visibility) or rd.texture_get_format(visibility).texture_type != RenderingDevice.TEXTURE_TYPE_2D:
		return RID()
	var format := rd.texture_get_format(visibility)
	if format.width != size.x or format.height != size.y:
		return RID()
	return visibility

func _render_callback(_stage: int, data: RenderData) -> void:
	if not _frame or _failed:
		return
	var rd := RenderingServer.get_rendering_device()
	var buffers := data.get_render_scene_buffers() as RenderSceneBuffersRD
	if not rd or not buffers or buffers.get_view_count() != 1:
		return
	if not buffers.has_texture(&"forward_clustered", &"normal_roughness"):
		return
	var color := buffers.get_color_layer(0)
	var depth := buffers.get_depth_layer(0)
	var normals := buffers.get_texture_slice(&"forward_clustered", &"normal_roughness", 0, 0, 1, 1)
	for texture: RID in [color, depth, normals]:
		if not rd.texture_is_valid(texture) or rd.texture_get_format(texture).texture_type != RenderingDevice.TEXTURE_TYPE_2D:
			return
	if rd.texture_get_format(color).format != RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT:
		return
	if not _pipeline.is_valid() and not _prepare(rd):
		_failed = true
		push_error("Unable to initialize ray-traced AO")
		return
	if not _scene:
		_scene = ClassDB.instantiate(&"RtRenderScene") as RefCounted
	var tlas: RID = _scene.call(&"update_scene", rd, _frame)
	if not tlas.is_valid():
		_valid = false
		return
	var full := buffers.get_internal_size()
	var lighting_enabled := _gi.x > 0 or _params.y > 0 or _sun.w > 0
	var half_res := lighting_enabled and _gi.w == 2 and full != Vector2i.ONE and not _up_failed
	var size := (full + Vector2i.ONE) / 2 if half_res else full
	var visibility := _scratch_texture(rd, buffers, size, half_res)
	if not visibility.is_valid():
		return
	if lighting_enabled and not _ensure_history(rd, size):
		return
	var seed := _sequence if _weight >= 0 else 0
	var lighting := PackedFloat32Array([_sun.x, _sun.y, _sun.z, _sun.w,
		_settings.x, _settings.y, _settings.z, seed])
	var scene_data := data.get_render_scene_data()
	var projection := scene_data.get_cam_projection()
	var trace_settings := Vector4(_gi.x, _gi.y, _gi.z, 2 if half_res else 1)
	var reflection_settings := _reflections
	var surface_count := 0
	var hit_inst_count := 0
	if _reflections.x > 0 and not _reflection_failed:
		reflection_settings.w = _sync_materials(rd)
		surface_count = _sync_surfaces(rd)
		hit_inst_count = _sync_hit_buffers(rd)
	else:
		if _material_buffer.is_valid():
			_free_materials(rd)
		if _surface_buffer.is_valid():
			_free_surfaces(rd)
		if _hit_instances_buffer.is_valid() or _hit_indices_buffer.is_valid() or _hit_vertices_buffer.is_valid():
			_free_hit_buffers(rd)
	var trans_count := _sync_transmissions(rd)
	if not _transmission_buffer.is_valid():
		return
	var transparency_settings := Vector4(trans_count, clampf(_transparency.y, 1.0, 4.0), surface_count, hit_inst_count)
	for v: Vector4 in [trace_settings, projection.x, projection.y, projection.z, projection.w, reflection_settings, transparency_settings]:
		lighting.append_array(PackedFloat32Array([v.x, v.y, v.z, v.w]))
	# Append 48 floats (192 bytes) of reflection hit-shading lighting parameters (336 bytes total).
	if _refl_lighting.size() == 48:
		lighting.append_array(_refl_lighting)
	else:
		var zeros := PackedFloat32Array()
		zeros.resize(48)
		lighting.append_array(zeros)
	# Keep the shared reflection layout intact and append the AO-only controls.
	lighting.append_array(PackedFloat32Array([_contact.x, _contact.y, _contact.z, _contact.w]))
	if rd.buffer_update(_light_buffer, 0, 352, lighting.to_byte_array()) != OK:
		return
	var uniforms: Array[RDUniform] = [
		_uniform(0, RenderingDevice.UNIFORM_TYPE_ACCELERATION_STRUCTURE, tlas),
		_uniform(1, RenderingDevice.UNIFORM_TYPE_IMAGE, visibility),
		_uniform(2, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, depth),
		_uniform(3, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, normals),
		_uniform(4, RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER, _light_buffer),
		_uniform(5, RenderingDevice.UNIFORM_TYPE_IMAGE, color),
	]
	var trace_uniforms := uniforms.duplicate()
	trace_uniforms.append(_uniform(6, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _transmission_buffer))
	var reflection_inputs: Array[RDUniform] = []
	if _material_buffer.is_valid() and _surface_buffer.is_valid() and _hit_instances_buffer.is_valid() and _hit_indices_buffer.is_valid() and _hit_vertices_buffer.is_valid():
		# Reuse the full-size lighting scratch texture once the resolve is done.
		reflection_inputs = uniforms.duplicate()
		reflection_inputs.append(_uniform(6, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _material_buffer))
		reflection_inputs.append(_uniform(7, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _transmission_buffer))
		reflection_inputs.append(_uniform(8, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _surface_buffer))
		reflection_inputs.append(_uniform(9, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _hit_instances_buffer))
		reflection_inputs.append(_uniform(10, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _hit_indices_buffer))
		reflection_inputs.append(_uniform(11, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, _hit_vertices_buffer))
		if half_res:
			var scratch := _scratch_texture(rd, buffers, full, false)
			if scratch.is_valid():
				reflection_inputs[1] = _uniform(1, RenderingDevice.UNIFORM_TYPE_IMAGE, scratch)
			else:
				reflection_inputs.clear()
	var inv := projection.inverse()
	var cam := scene_data.get_cam_transform()
	var values := PackedFloat32Array()
	for v: Vector4 in [inv.x, inv.y, inv.z, inv.w,
			Vector4(cam.basis.x.x, cam.basis.x.y, cam.basis.x.z, cam.origin.x),
			Vector4(cam.basis.y.x, cam.basis.y.y, cam.basis.y.z, cam.origin.y),
			Vector4(cam.basis.z.x, cam.basis.z.y, cam.basis.z.z, cam.origin.z), _params]:
		values.append_array(PackedFloat32Array([v.x, v.y, v.z, v.w]))
	if not lighting_enabled:
		if not _history.is_empty():
			_free_history(rd)
		if not reflection_inputs.is_empty():
			_reflect(rd, full, reflection_inputs, values)
		return
	var bindings := UniformSetCacheRD.get_cache(_shader, 0, trace_uniforms)
	if not bindings.is_valid() or not rd.uniform_set_is_valid(bindings):
		return
	uniforms[0] = _uniform(0, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, visibility)
	uniforms[1] = _uniform(1, RenderingDevice.UNIFORM_TYPE_IMAGE, color)
	uniforms[4] = _uniform(4, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, _history[0])
	# Reversing all four swaps both pairs: visibility at the ends, GI inside.
	uniforms[5] = _uniform(5, RenderingDevice.UNIFORM_TYPE_IMAGE, _history[3])
	uniforms.append(_uniform(6, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, _history[1]))
	uniforms.append(_uniform(7, RenderingDevice.UNIFORM_TYPE_IMAGE, _history[2]))
	uniforms.append(_uniform(8, RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER, _light_buffer))
	var resolve := UniformSetCacheRD.get_cache(_resolve_shader, 0, uniforms)
	if not resolve.is_valid() or not rd.uniform_set_is_valid(resolve):
		return
	var up := RID()
	if half_res:
		if not _up_pipeline.is_valid():
			var file := _upsample_file
			var spirv := file.get_spirv() if file else null
			if not spirv or not spirv.compile_error_compute.is_empty():
				_up_failed = true
				push_warning("RT upsampling unavailable, switching to full resolution")
				return
			_up_shader = rd.shader_create_from_spirv(spirv)
			if _up_shader.is_valid():
				_up_pipeline = rd.compute_pipeline_create(_up_shader)
			if not _up_pipeline.is_valid():
				_up_failed = true
				push_warning("RT upsampling pipeline unavailable, switching to full resolution")
				return
		uniforms.resize(5)
		uniforms[0] = _uniform(0, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, _history[3])
		uniforms[4] = _uniform(4, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, _history[2])
		up = UniformSetCacheRD.get_cache(_up_shader, 0, uniforms)
		if not up.is_valid() or not rd.uniform_set_is_valid(up):
			return
	# Both clip spaces use viewport Y down, matching the shader's texel coordinates.
	if projection.y.y > 0:
		projection = Projection(Vector4(1,0,0,0), Vector4(0,-1,0,0), Vector4(0,0,1,0), Vector4(0,0,0,1)) * projection
	# Subtract positions before matrix multiplication to keep world offsets small.
	var previous_inverse := _previous_camera.basis.inverse()
	var relative := Transform3D(previous_inverse * cam.basis, previous_inverse * (cam.origin - _previous_camera.origin))
	var reprojection := _previous_projection * Projection(relative) * projection.inverse()
	var blend := _weight if _valid and _last_frame + 1 == _stamp else 0.0
	# A changing time of day should not reset accumulation every frame.
	# Fade history over a fraction of the solar disk, rejecting abrupt turns.
	var direction := Vector3(_sun.x, _sun.y, _sun.z)
	if _sun.w > 0:
		var tolerance := maxf(0.002, _settings.x * 0.25)
		blend *= 1.0 - smoothstep(0.0, tolerance, direction.distance_to(_previous_light))
	var resolve_values := values.duplicate()
	for col in 4:
		for row in 4:
			resolve_values[col * 4 + row] = reprojection[col][row]
	# The resolve pass uses the spare camera components for linear depth.
	resolve_values[19] = projection.z.z
	resolve_values[23] = projection.w.z
	resolve_values[27] = projection.z.w
	resolve_values[28] = maxf(0.0, blend)
	resolve_values[29] = _previous_projection.z.z
	resolve_values[30] = _previous_projection.w.z
	resolve_values[31] = _previous_projection.z.w
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, _pipeline)
	rd.compute_list_bind_uniform_set(list, bindings, 0)
	rd.compute_list_set_push_constant(list, values.to_byte_array(), 128)
	rd.compute_list_dispatch(list, ceili(size.x / 8.0), ceili(size.y / 8.0), 1)
	rd.compute_list_add_barrier(list)
	rd.compute_list_bind_compute_pipeline(list, _resolve_pipeline)
	rd.compute_list_bind_uniform_set(list, resolve, 0)
	rd.compute_list_set_push_constant(list, resolve_values.to_byte_array(), 128)
	rd.compute_list_dispatch(list, ceili(size.x / 8.0), ceili(size.y / 8.0), 1)
	if half_res:
		rd.compute_list_end()
		list = rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(list, _up_pipeline)
		rd.compute_list_bind_uniform_set(list, up, 0)
		resolve_values[28] = _gi.x
		rd.compute_list_set_push_constant(list, resolve_values.to_byte_array(), 128)
		rd.compute_list_dispatch(list, ceili(full.x / 8.0), ceili(full.y / 8.0), 1)
	rd.compute_list_end()
	if not reflection_inputs.is_empty():
		_reflect(rd, full, reflection_inputs, values)
	_history.reverse()
	_previous_projection = projection
	_previous_camera = cam
	_previous_light = direction
	_valid = _weight > 0
	_last_frame = _stamp
	_sequence = (_sequence + 1) % 4096
