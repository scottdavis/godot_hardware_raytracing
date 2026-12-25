extends Node3D

const RAY_TRACED_AO_SCRIPT: GDScript = preload("res://addons/hardware_raytracing/ray_traced_ao.gd")

const DEFAULT_ORBIT_TARGET: Vector3 = Vector3(0.0, 0.95, -0.35)
const DEFAULT_ORBIT_YAW: float = 0.56
const DEFAULT_ORBIT_PITCH: float = -0.38
const DEFAULT_ORBIT_DISTANCE: float = 10.4
const MIN_ORBIT_DISTANCE: float = 3.8
const MAX_ORBIT_DISTANCE: float = 16.0
const MIN_ORBIT_PITCH: float = -1.25
const MAX_ORBIT_PITCH: float = -0.10

const ORB_RADIUS: float = 0.30
const ORB_TRACK_CENTER: Vector3 = Vector3(0.20, 0.30, 1.72)
const ORB_TRACK_RX: float = 1.60
const ORB_TRACK_RZ: float = 0.52
const ORB_ANGULAR_SPEED: float = 0.62

const HOVER_PEDESTAL_TOP_Y: float = 0.14
const HOVER_CUBE_HALF: float = 0.21
const HOVER_BASE_POS: Vector3 = Vector3(-2.38, 0.0, 1.55)

const DEFAULT_AO_RADIUS: float = 1.20
const DEFAULT_AO_STRENGTH: float = 0.85
const DEFAULT_AO_SAMPLES: int = 8

const DEFAULT_SUN_STRENGTH: float = 0.62
const DEFAULT_SUN_ANGLE: float = 1.5
const DEFAULT_SUN_SAMPLES: int = 2

const DEFAULT_REFLECTION_STRENGTH: float = 1.0
const DEFAULT_REFLECTION_DISTANCE: float = 24.0
const DEFAULT_REFLECTION_MAX_ROUGHNESS: float = 0.36

@onready var _camera: Camera3D = $Camera3D
@onready var _scene_root: Node3D = $SceneRoot
@onready var _world_env: WorldEnvironment = $WorldEnvironment
@onready var _key_light: DirectionalLight3D = $KeyLight

var _ao: Node = null
var _ao_supported: bool = false
var _ao_enabled: bool = true
var _ao_radius: float = DEFAULT_AO_RADIUS
var _ao_strength: float = DEFAULT_AO_STRENGTH
var _ao_samples: int = DEFAULT_AO_SAMPLES

var _sun_enabled: bool = true
var _sun_strength: float = DEFAULT_SUN_STRENGTH
var _sun_angle: float = DEFAULT_SUN_ANGLE
var _sun_samples: int = DEFAULT_SUN_SAMPLES
var _gi_enabled := true
var _gi_button: Button
var _reflection_enabled: bool = false
var _reflection_strength: float = DEFAULT_REFLECTION_STRENGTH
var _reflection_distance: float = DEFAULT_REFLECTION_DISTANCE
var _reflection_max_roughness: float = DEFAULT_REFLECTION_MAX_ROUGHNESS
var _reflection_button: Button = null
var _offscreen_button: Button
var _temporal_enabled: bool = true

var _motion_paused: bool = false
var _motion_time: float = 0.0

const Caldera = preload("res://caldera/caldera.gd")
static var show_caldera := true
var _caldera: Caldera
var _target := DEFAULT_ORBIT_TARGET
var _orbit_yaw: float = DEFAULT_ORBIT_YAW
var _orbit_pitch: float = DEFAULT_ORBIT_PITCH
var _orbit_distance: float = DEFAULT_ORBIT_DISTANCE
var _orbit_dragging: bool = false

var _rolling_orb: MeshInstance3D = null
var _orb_prev_pos: Vector3 = Vector3.ZERO
var _hover_block: Node3D = null

var _ao_button: Button = null
var _sun_button: Button = null
var _temporal_button: Button = null
var _pause_button: Button = null
var _ao_controls: VBoxContainer = null
var _sun_controls: VBoxContainer = null
var _radius_slider: HSlider = null
var _radius_value: Label = null
var _strength_slider: HSlider = null
var _strength_value: Label = null
var _samples_slider: HSlider = null
var _samples_value: Label = null
var _sun_strength_slider: HSlider = null
var _sun_strength_value: Label = null
var _sun_angle_slider: HSlider = null
var _sun_angle_value: Label = null
var _sun_samples_slider: HSlider = null
var _sun_samples_value: Label = null
var _status_notice: Label = null
var _hint_label: Label = null
var _fps_label: Label = null
var _fps_accum: float = 0.0

var _mat_travertine: StandardMaterial3D = null
var _mat_plaster: StandardMaterial3D = null
var _mat_sandstone: StandardMaterial3D = null
var _mat_terracotta: StandardMaterial3D = null
var _mat_slate: StandardMaterial3D = null
var _mat_cerulean: StandardMaterial3D = null
var _mat_mist: StandardMaterial3D = null
var _mat_brass: StandardMaterial3D = null


func _ready() -> void:
	_configure_rendering()
	if show_caldera:
		_caldera = Caldera.new()
		_scene_root.add_child(_caldera)
		_caldera.build(_world_env, _key_light, $FillLight)
		_reset_camera()
	else:
		_create_materials()
		_build_scene()
		_build_overhead_strips()
	_update_camera_transform()
	_setup_ray_traced_ao()
	if _caldera and not _ao_supported:
		_caldera.add_fallback_lights()
	_build_hud()
	_sync_hud_state()


func _configure_rendering() -> void:
	if get_tree().current_scene == self and DisplayServer.get_name() != "headless":
		var window := get_window()
		window.content_scale_size = Vector2i(1152, 648)
		var available := DisplayServer.screen_get_usable_rect(window.current_screen)
		if not window.is_embedded() and window.mode == Window.MODE_WINDOWED:
			var width := mini(1920, mini(available.size.x - 48, int((available.size.y - 80) * 16.0 / 9.0)))
			window.size = Vector2i(width, roundi(width * 9.0 / 16.0))
			window.position = available.get_center() - window.size / 2
		window.scaling_3d_scale = clampf(2560.0 / maxf(1.0, window.size.x), 1.0, 2.0)
	var vp: Viewport = get_viewport()
	if vp != null:
		vp.msaa_3d = Viewport.MSAA_DISABLED
		vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
	if _world_env != null and _world_env.environment != null:
		var env: Environment = _world_env.environment
		env.ssao_enabled = false
		env.ssil_enabled = false
		env.sdfgi_enabled = false
		env.ssr_enabled = false
		env.glow_enabled = false


func _create_materials() -> void:
	_mat_travertine = _make_material(Color(0.86, 0.82, 0.76), 0.88, 0.0)
	_mat_plaster = _make_material(Color(0.91, 0.87, 0.81), 0.92, 0.0)
	_mat_sandstone = _make_material(Color(0.83, 0.72, 0.58), 0.85, 0.0)
	_mat_terracotta = _make_material(Color(0.75, 0.44, 0.31), 0.82, 0.0)
	_mat_slate = _make_material(Color(0.39, 0.48, 0.59), 0.84, 0.0)
	_mat_cerulean = _make_material(Color(0.28, 0.40, 0.54), 0.76, 0.05)
	_mat_mist = _make_material(Color(0.76, 0.81, 0.86), 0.80, 0.0)
	_mat_brass = _make_material(Color(0.80, 0.65, 0.40), 0.42, 0.35)


func _make_material(albedo: Color, roughness: float, metallic: float) -> StandardMaterial3D:
	var mat: StandardMaterial3D = StandardMaterial3D.new()
	mat.albedo_color = albedo
	mat.roughness = roughness
	mat.metallic = metallic
	return mat


func _build_scene() -> void:
	_build_courtyard_floor()
	_build_back_pavilion()
	_build_left_stairs()
	_build_central_dais_and_sculptures()
	_build_right_fin_screen()
	_build_moving_elements()


# Above the initial camera frustum. Their reflections stay on the near floor.
func _build_overhead_strips() -> void:
	var rig := Node3D.new()
	rig.name = "OverheadLights"
	_scene_root.add_child(rig)
	rig.rotation.y = DEFAULT_ORBIT_YAW
	rig.position = Vector3(0, 5.55, -0.35)
	for i in 3:
		var mat := _make_material(Color.BLACK, 0.9, 0.0)
		mat.emission_enabled = true
		mat.emission = Color(0.18, 0.84, 1.0) if i != 1 else Color(1.0, 0.46, 0.12)
		mat.emission_energy_multiplier = 10.0
		_add_box(rig, "Strip%d" % i, Vector3(3.2, 0.12, 0.32),
			Vector3(-2.55, 0, -5.6 - i * 0.65), mat)


func _build_courtyard_floor() -> void:
	# Main solid floor slab (top surface sits strictly at Y = 0.0).
	_add_box(_scene_root, "FloorSlab", Vector3(18.0, 0.40, 18.0), Vector3(0.0, -0.20, 0.0),
		_make_material(Color(0.26, 0.31, 0.38), 0.06, 0.0))

	# Low perimeter apron curbs framing the courtyard with crisp reveal seams.
	var curb_mesh_wide: BoxMesh = _make_box_mesh(Vector3(3.40, 0.035, 0.82))
	_add_mesh(_scene_root, "ApronFrontLeft", curb_mesh_wide, Vector3(-1.80, 0.0175, 3.05), _mat_plaster)
	_add_mesh(_scene_root, "ApronFrontRight", curb_mesh_wide, Vector3(1.80, 0.0175, 3.05), _mat_plaster)

	var curb_mesh_side: BoxMesh = _make_box_mesh(Vector3(0.75, 0.035, 4.40))
	_add_mesh(_scene_root, "ApronSideRight", curb_mesh_side, Vector3(3.85, 0.0175, 0.30), _mat_mist)


func _build_back_pavilion() -> void:
	var pavilion: Node3D = Node3D.new()
	pavilion.name = "BackPavilion"
	_scene_root.add_child(pavilion)

	# Rear continuous architectural wall (front face at Z = -2.85).
	_add_box(pavilion, "RearWall", Vector3(7.60, 3.30, 0.40), Vector3(0.0, 1.65, -3.05), _mat_plaster)
	# Subtle parapet coping cap along the top edge.
	_add_box(pavilion, "RearParapet", Vector3(7.76, 0.12, 0.50), Vector3(0.0, 3.36, -3.05), _mat_travertine)

	# Deep recessed cool-slate alcove framed by two thick piers and an upper lintel.
	_add_box(pavilion, "AlcoveBackPanel", Vector3(1.90, 2.50, 0.08), Vector3(-1.20, 1.25, -2.81), _mat_slate)
	var pier_mesh: BoxMesh = _make_box_mesh(Vector3(0.60, 3.30, 0.85))
	_add_mesh(pavilion, "AlcovePierLeft", pier_mesh, Vector3(-2.45, 1.65, -2.425), _mat_travertine)
	_add_mesh(pavilion, "AlcovePierRight", pier_mesh, Vector3(0.05, 1.65, -2.425), _mat_travertine)
	_add_box(pavilion, "AlcoveLintel", Vector3(1.90, 0.80, 0.85), Vector3(-1.20, 2.90, -2.425), _mat_travertine)

	# Interior alcove stepped plinth and sandstone cylindrical vessel.
	_add_box(pavilion, "AlcovePlinth", Vector3(1.05, 0.24, 0.68), Vector3(-1.20, 0.12, -2.42), _mat_mist)
	var vessel_mesh: CylinderMesh = _make_cylinder_mesh(0.28, 0.28, 1.12, 20)
	_add_mesh(pavilion, "AlcoveCylinder", vessel_mesh, Vector3(-1.20, 0.24 + 0.56, -2.44), _mat_sandstone)
	var vessel_cap: CylinderMesh = _make_cylinder_mesh(0.32, 0.32, 0.10, 20)
	_add_mesh(pavilion, "AlcoveCylinderCap", vessel_cap, Vector3(-1.20, 0.24 + 1.12 + 0.05, -2.44), _mat_terracotta)

	# Right colonnade portico: raised floor, three classical-minimal columns, and overhanging roof beam.
	_add_box(pavilion, "PorticoFloor", Vector3(3.40, 0.14, 1.35), Vector3(2.05, 0.07, -2.22), _mat_travertine)

	var col_base_mesh: BoxMesh = _make_box_mesh(Vector3(0.52, 0.16, 0.52))
	var col_shaft_mesh: CylinderMesh = _make_cylinder_mesh(0.19, 0.20, 2.18, 20)
	var col_cap_mesh: BoxMesh = _make_box_mesh(Vector3(0.50, 0.14, 0.50))
	var col_x_positions: Array[float] = [0.95, 1.98, 3.02]
	for i: int in range(col_x_positions.size()):
		var cx: float = col_x_positions[i]
		var cz: float = -1.80
		_add_mesh(pavilion, "ColumnBase_%d" % i, col_base_mesh, Vector3(cx, 0.14 + 0.08, cz), _mat_sandstone)
		_add_mesh(pavilion, "ColumnShaft_%d" % i, col_shaft_mesh, Vector3(cx, 0.30 + 1.09, cz), _mat_plaster)
		_add_mesh(pavilion, "ColumnCap_%d" % i, col_cap_mesh, Vector3(cx, 2.48 + 0.07, cz), _mat_sandstone)

	# Overhanging entablature beam bridging the three columns back to the rear wall.
	_add_box(pavilion, "PorticoEntablature", Vector3(3.45, 0.68, 1.48), Vector3(2.05, 2.62 + 0.34, -2.30), _mat_travertine)


func _build_left_stairs() -> void:
	var stairs: Node3D = Node3D.new()
	stairs.name = "LeftStairs"
	_scene_root.add_child(stairs)

	# Four ascending travertine steps tucked against a cool-slate cheek wall.
	var step_depths: Array[float] = [2.20, 1.72, 1.24, 0.76]
	var step_height: float = 0.22
	var back_z: float = -1.60
	for i: int in range(step_depths.size()):
		var depth: float = step_depths[i]
		var center_z: float = back_z + depth * 0.5
		var center_y: float = float(i) * step_height + step_height * 0.5
		var mat: StandardMaterial3D = _mat_travertine if (i % 2 == 0) else _mat_plaster
		_add_box(stairs, "Step_%d" % i, Vector3(1.40, step_height, depth), Vector3(-2.75, center_y, center_z), mat)

	# Flanking cool-slate cheek wall creating sharp riser/wall interior corners.
	_add_box(stairs, "CheekWall", Vector3(0.32, 1.48, 2.35), Vector3(-3.61, 0.74, -0.52), _mat_slate)

	# Miniature terracotta trilithon portal resting on the top landing (Y = 0.88).
	var landing_y: float = 0.88
	var mini_pier: BoxMesh = _make_box_mesh(Vector3(0.24, 0.68, 0.28))
	_add_mesh(stairs, "PortalPierLeft", mini_pier, Vector3(-3.04, landing_y + 0.34, -1.24), _mat_terracotta)
	_add_mesh(stairs, "PortalPierRight", mini_pier, Vector3(-2.46, landing_y + 0.34, -1.24), _mat_terracotta)
	_add_box(stairs, "PortalLintel", Vector3(0.92, 0.18, 0.34), Vector3(-2.75, landing_y + 0.68 + 0.09, -1.24), _mat_sandstone)


func _build_central_dais_and_sculptures() -> void:
	var dais: Node3D = Node3D.new()
	dais.name = "CentralDais"
	_scene_root.add_child(dais)

	# Two-tier stepped stone dais (lower top Y = 0.12, upper top Y = 0.26).
	_add_box(dais, "DaisLower", Vector3(2.90, 0.12, 2.30), Vector3(0.0, 0.06, -0.35), _mat_mist)
	_add_box(dais, "DaisUpper", Vector3(2.46, 0.14, 1.88), Vector3(0.0, 0.19, -0.35), _mat_plaster)

	var top_y: float = 0.26

	# Hero pale-mist sphere resting directly on the dais.
	var hero_sphere: SphereMesh = _make_sphere_mesh(0.50, 26, 14)
	_add_mesh(dais, "HeroSphere", hero_sphere, Vector3(-0.48, top_y + 0.50, -0.18), _mat_mist)

	# Warm terracotta monolithic stele rotated slightly to form a tight wedge crevice with the sphere.
	var stele: MeshInstance3D = _add_box(
		dais,
		"TerracottaStele",
		Vector3(0.62, 1.48, 0.42),
		Vector3(0.42, top_y + 0.74, -0.52),
		_mat_terracotta
	)
	stele.rotation_degrees = Vector3(0.0, -18.0, 0.0)

	# Resting slate-blue torus with a nested warm-sandstone drum inside its central cavity.
	var torus_mesh: TorusMesh = TorusMesh.new()
	torus_mesh.inner_radius = 0.20
	torus_mesh.outer_radius = 0.42
	torus_mesh.rings = 24
	torus_mesh.ring_segments = 14
	var torus_tube_r: float = (torus_mesh.outer_radius - torus_mesh.inner_radius) * 0.5
	_add_mesh(dais, "SlateTorus", torus_mesh, Vector3(0.44, top_y + torus_tube_r, 0.16), _mat_slate)

	var inner_drum: CylinderMesh = _make_cylinder_mesh(0.14, 0.14, 0.42, 18)
	_add_mesh(dais, "NestedDrum", inner_drum, Vector3(0.44, top_y + 0.21, 0.16), _mat_sandstone)

	# Companion sandstone sphere tucked closely beside the hero sphere.
	var small_sphere: SphereMesh = _make_sphere_mesh(0.21, 20, 12)
	_add_mesh(dais, "CompanionSphere", small_sphere, Vector3(-0.96, top_y + 0.21, 0.32), _mat_sandstone)

	# Small brushed-brass accent cube resting near the front-center dais edge.
	var brass_cube: MeshInstance3D = _add_box(
		dais,
		"BrassCube",
		Vector3(0.26, 0.26, 0.26),
		Vector3(-0.14, top_y + 0.13, 0.36),
		_mat_brass
	)
	brass_cube.rotation_degrees = Vector3(0.0, 24.0, 0.0)


func _build_right_fin_screen() -> void:
	var screen: Node3D = Node3D.new()
	screen.name = "RightFinScreen"
	_scene_root.add_child(screen)

	# Low travertine bench slab (top Y = 0.32).
	_add_box(screen, "BenchSlab", Vector3(0.82, 0.32, 1.85), Vector3(2.82, 0.16, 0.05), _mat_travertine)

	# Four closely spaced cool-slate vertical fins creating deep ambient-occluded bays.
	var fin_mesh: BoxMesh = _make_box_mesh(Vector3(0.14, 1.38, 0.56))
	var fin_z_positions: Array[float] = [-0.68, -0.20, 0.28, 0.76]
	for i: int in range(fin_z_positions.size()):
		_add_mesh(screen, "Fin_%d" % i, fin_mesh, Vector3(2.92, 0.32 + 0.69, fin_z_positions[i]), _mat_slate)

	# Sandstone tie-beam capping all four fins.
	_add_box(screen, "FinTieBeam", Vector3(0.36, 0.14, 1.76), Vector3(2.92, 1.77, 0.04), _mat_sandstone)


func _build_moving_elements() -> void:
	# Moving element 1: Rolling cerulean orb with a thin brass equatorial band.
	var orb_mesh: SphereMesh = _make_sphere_mesh(ORB_RADIUS, 24, 14)
	_rolling_orb = _add_mesh(_scene_root, "RollingOrb", orb_mesh, _orb_position_at(0.0), _mat_cerulean)
	_orb_prev_pos = _rolling_orb.position

	var collar_mesh: TorusMesh = TorusMesh.new()
	collar_mesh.inner_radius = ORB_RADIUS - 0.015
	collar_mesh.outer_radius = ORB_RADIUS + 0.014
	collar_mesh.rings = 24
	collar_mesh.ring_segments = 10
	_add_mesh(_rolling_orb, "OrbBrassCollar", collar_mesh, Vector3.ZERO, _mat_brass)

	# Moving element 2: Low pedestal + vertically bobbing warm-terracotta block (shows dynamic height falloff).
	_add_box(
		_scene_root,
		"HoverPedestal",
		Vector3(0.84, HOVER_PEDESTAL_TOP_Y, 0.84),
		Vector3(HOVER_BASE_POS.x, HOVER_PEDESTAL_TOP_Y * 0.5, HOVER_BASE_POS.z),
		_mat_mist
	)

	_hover_block = Node3D.new()
	_hover_block.name = "HoverBlock"
	_scene_root.add_child(_hover_block)
	_add_box(_hover_block, "HoverCube", Vector3(0.42, 0.42, 0.42), Vector3.ZERO, _mat_terracotta)
	_add_box(_hover_block, "HoverCap", Vector3(0.30, 0.04, 0.30), Vector3(0.0, 0.23, 0.0), _mat_brass)
	_update_hover_block(0.0)


func _make_box_mesh(size: Vector3) -> BoxMesh:
	var mesh: BoxMesh = BoxMesh.new()
	mesh.size = size
	return mesh


func _make_sphere_mesh(radius: float, radial_segments: int, rings: int) -> SphereMesh:
	var mesh: SphereMesh = SphereMesh.new()
	mesh.radius = radius
	mesh.height = radius * 2.0
	mesh.radial_segments = radial_segments
	mesh.rings = rings
	return mesh


func _make_cylinder_mesh(top_radius: float, bottom_radius: float, height: float, radial_segments: int) -> CylinderMesh:
	var mesh: CylinderMesh = CylinderMesh.new()
	mesh.top_radius = top_radius
	mesh.bottom_radius = bottom_radius
	mesh.height = height
	mesh.radial_segments = radial_segments
	mesh.rings = 1
	return mesh


func _add_box(parent: Node3D, node_name: String, size: Vector3, pos: Vector3, mat: StandardMaterial3D) -> MeshInstance3D:
	return _add_mesh(parent, node_name, _make_box_mesh(size), pos, mat)


func _add_mesh(parent: Node3D, node_name: String, mesh: Mesh, pos: Vector3, mat: StandardMaterial3D) -> MeshInstance3D:
	var mi: MeshInstance3D = MeshInstance3D.new()
	mi.name = node_name
	mi.mesh = mesh
	mi.material_override = mat
	mi.position = pos
	parent.add_child(mi)
	return mi


func _effective_ao_strength() -> float:
	return _ao_strength if (_ao_supported and _ao_enabled) else 0.0


func _effective_sun_strength() -> float:
	return _sun_strength if (_ao_supported and _sun_enabled) else 0.0


func _effective_reflection_strength() -> float:
	return _reflection_strength if (_ao_supported and _reflection_enabled) else 0.0


func _setup_ray_traced_ao() -> void:
	var ao_instance: Variant = RAY_TRACED_AO_SCRIPT.new()
	if not (ao_instance is Node):
		_ao_supported = false
		_ao_enabled = false
		_sun_enabled = false
		_gi_enabled = false
		_reflection_enabled = false
		_temporal_enabled = false
		if _key_light != null:
			_key_light.shadow_enabled = true
		return

	_ao = ao_instance as Node
	_ao.set("scene_root", _scene_root)
	_ao.set("half_resolution", true)
	_ao.set("sun", _key_light)
	_ao.set("gi_strength", 1.3 if _caldera else 0.6)
	_ao.set("active", true)
	_ao.set("radius", _ao_radius)
	_ao.set("strength", _ao_strength if _ao_enabled else 0.0)
	_ao.set("samples", _ao_samples)
	_ao.set("sun_strength", _sun_strength if _sun_enabled else 0.0)
	_ao.set("sun_angle", _sun_angle)
	_ao.set("sun_samples", _sun_samples)
	_ao.set("temporal", _temporal_enabled)

	_reflection_enabled = true
	_ao.set("reflection_strength", _reflection_strength)
	_ao.set("reflection_distance", _reflection_distance)
	_ao.set("reflection_max_roughness", _reflection_max_roughness)

	_camera.add_child(_ao)

	if _ao.has_method("is_supported"):
		_ao_supported = bool(_ao.call("is_supported"))
	else:
		_ao_supported = false

	if _ao_supported:
		_ao.set("active", true)
		_ao.set("strength", _effective_ao_strength())
		_ao.set("sun_strength", _effective_sun_strength())
		_ao.set("reflection_strength", _effective_reflection_strength())
		if _key_light != null:
			# Keep raster sun shadows off while hardware RT is supported so toggling S
			# compares ray-traced sunlight shadows cleanly against unshadowed direct light.
			_key_light.shadow_enabled = false
	else:
		_ao_enabled = false
		_sun_enabled = false
		_gi_enabled = false
		_reflection_enabled = false
		_temporal_enabled = false
		_ao.set("reflection_strength", 0.0)
		_ao.set("active", false)
		if _key_light != null:
			_key_light.shadow_enabled = true


func _process(delta: float) -> void:
	if not _motion_paused:
		_motion_time += delta
		if _caldera:
			_caldera.animate(_motion_time)
		else:
			_update_rolling_orb(_motion_time)
			_update_hover_block(_motion_time)

	_fps_accum += delta
	if _fps_accum >= 0.25:
		_fps_accum = 0.0
		if _fps_label != null:
			_fps_label.text = "%d FPS" % Engine.get_frames_per_second()


func _orb_position_at(t: float) -> Vector3:
	var angle: float = t * ORB_ANGULAR_SPEED
	return Vector3(
		ORB_TRACK_CENTER.x + cos(angle) * ORB_TRACK_RX,
		ORB_RADIUS,
		ORB_TRACK_CENTER.z + sin(angle) * ORB_TRACK_RZ
	)


func _update_rolling_orb(t: float) -> void:
	if _rolling_orb == null:
		return
	var next_pos: Vector3 = _orb_position_at(t)
	var disp: Vector3 = next_pos - _orb_prev_pos
	var dist: float = disp.length()
	if dist > 0.0001:
		var move_dir: Vector3 = disp / dist
		var roll_axis: Vector3 = Vector3.UP.cross(move_dir).normalized()
		if roll_axis.length_squared() > 0.0001:
			var roll_angle: float = dist / ORB_RADIUS
			_rolling_orb.basis = Basis(roll_axis, roll_angle) * _rolling_orb.basis
			_rolling_orb.basis = _rolling_orb.basis.orthonormalized()
	_rolling_orb.position = next_pos
	_orb_prev_pos = next_pos


func _update_hover_block(t: float) -> void:
	if _hover_block == null:
		return
	# Smooth wave that lingers gently near the pedestal to showcase tight contact shadow darkening.
	var wave: float = 0.5 - 0.5 * cos(t * 1.15)
	var clearance: float = lerpf(0.03, 0.54, wave)
	_hover_block.position = Vector3(
		HOVER_BASE_POS.x,
		HOVER_PEDESTAL_TOP_Y + HOVER_CUBE_HALF + clearance,
		HOVER_BASE_POS.z
	)
	_hover_block.rotation = Vector3(0.0, t * 0.45, 0.0)


func _update_camera_transform() -> void:
	if _camera == null:
		return
	var cos_pitch: float = cos(_orbit_pitch)
	var offset: Vector3 = Vector3(
		_orbit_distance * cos_pitch * sin(_orbit_yaw),
		_orbit_distance * sin(-_orbit_pitch),
		_orbit_distance * cos_pitch * cos(_orbit_yaw)
	)
	_camera.look_at_from_position(_target + offset, _target, Vector3.UP)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey:
		var key_event: InputEventKey = event as InputEventKey
		if key_event.pressed and not key_event.echo:
			if key_event.keycode == KEY_B and get_tree().current_scene == self:
				show_caldera = not show_caldera
				get_tree().reload_current_scene.call_deferred()
			elif key_event.keycode == KEY_H:
				$HudLayer.visible = not $HudLayer.visible
			elif key_event.keycode == KEY_SPACE:
				_toggle_ao()
				get_viewport().set_input_as_handled()
			elif key_event.keycode == KEY_S:
				_toggle_sun()
				get_viewport().set_input_as_handled()
			elif key_event.keycode == KEY_G:
				_toggle_gi()
				get_viewport().set_input_as_handled()
			elif key_event.keycode == KEY_O:
				_toggle_offscreen()
				get_viewport().set_input_as_handled()
			elif key_event.keycode == KEY_F:
				_toggle_reflections()
				get_viewport().set_input_as_handled()
			elif key_event.keycode == KEY_T:
				_toggle_temporal()
				get_viewport().set_input_as_handled()
			elif key_event.keycode == KEY_P:
				_toggle_motion()
				get_viewport().set_input_as_handled()
			elif key_event.keycode == KEY_R:
				_reset_camera()
				get_viewport().set_input_as_handled()
	elif event is InputEventMouseButton:
		var mb: InputEventMouseButton = event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT:
			_orbit_dragging = mb.pressed
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_UP:
			_orbit_distance = clampf(_orbit_distance * 0.92, MIN_ORBIT_DISTANCE, MAX_ORBIT_DISTANCE)
			_update_camera_transform()
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_orbit_distance = clampf(_orbit_distance * 1.09, MIN_ORBIT_DISTANCE, MAX_ORBIT_DISTANCE)
			_update_camera_transform()
	elif event is InputEventMouseMotion:
		if _orbit_dragging:
			var mm: InputEventMouseMotion = event as InputEventMouseMotion
			if (mm.button_mask & MOUSE_BUTTON_MASK_LEFT) == 0:
				_orbit_dragging = false
			else:
				_orbit_yaw -= mm.relative.x * 0.006
				_orbit_pitch = clampf(_orbit_pitch - mm.relative.y * 0.005, MIN_ORBIT_PITCH, MAX_ORBIT_PITCH)
				_update_camera_transform()


func _toggle_ao() -> void:
	if not _ao_supported or _ao == null:
		return
	_ao_enabled = not _ao_enabled
	if _ao_enabled and _ao_strength <= 0.001:
		_ao_strength = DEFAULT_AO_STRENGTH
		if _strength_slider != null:
			_strength_slider.set_value_no_signal(_ao_strength)
	_ao.set("active", true)
	_ao.set("strength", _effective_ao_strength())
	_sync_hud_state()


func _toggle_sun() -> void:
	if not _ao_supported or _ao == null:
		return
	_sun_enabled = not _sun_enabled
	if _sun_enabled and _sun_strength <= 0.001:
		_sun_strength = DEFAULT_SUN_STRENGTH
		if _sun_strength_slider != null:
			_sun_strength_slider.set_value_no_signal(_sun_strength)
	_ao.set("active", true)
	_ao.set("sun_strength", _effective_sun_strength())
	_sync_hud_state()


func _toggle_gi() -> void:
	if not _ao_supported or _ao == null:
		return
	_gi_enabled = not _gi_enabled
	_ao.set("gi_strength", (1.3 if _caldera else 0.6) if _gi_enabled else 0.0)
	_sync_hud_state()


func _toggle_offscreen() -> void:
	if _offscreen_button and not _offscreen_button.disabled:
		_ao.set("offscreen_reflections", not bool(_ao.get("offscreen_reflections")))
		_sync_hud_state()


func _toggle_reflections() -> void:
	if not _ao_supported or _ao == null:
		return
	_reflection_enabled = not _reflection_enabled
	_ao.set("active", true)
	_ao.set("reflection_strength", _effective_reflection_strength())
	_sync_hud_state()


func _toggle_temporal() -> void:
	if not _ao_supported or _ao == null:
		return
	_temporal_enabled = not _temporal_enabled
	_ao.set("temporal", _temporal_enabled)
	_sync_hud_state()


func _toggle_motion() -> void:
	_motion_paused = not _motion_paused
	_sync_hud_state()


func _reset_camera() -> void:
	if _caldera:
		_target = Vector3(0, 1.1, 0)
		_orbit_yaw = 0.0
		_orbit_pitch = -0.115
		_orbit_distance = 8.8
		_update_camera_transform()
		return
	_orbit_yaw = DEFAULT_ORBIT_YAW
	_orbit_pitch = DEFAULT_ORBIT_PITCH
	_orbit_distance = DEFAULT_ORBIT_DISTANCE
	_update_camera_transform()


func _on_radius_changed(value: float) -> void:
	_ao_radius = clampf(value, 0.20, 3.00)
	if _ao != null:
		_ao.set("radius", _ao_radius)
	if _radius_value != null:
		_radius_value.text = "%.2fm" % _ao_radius


func _on_strength_changed(value: float) -> void:
	_ao_strength = clampf(value, 0.0, 1.0)
	if _ao_supported:
		if _ao_strength > 0.0 and not _ao_enabled:
			_ao_enabled = true
		elif _ao_strength <= 0.0 and _ao_enabled:
			_ao_enabled = false
		if _ao != null:
			_ao.set("active", true)
			_ao.set("strength", _effective_ao_strength())
	_sync_hud_state()


func _on_samples_changed(value: float) -> void:
	_ao_samples = clampi(int(roundf(value)), 1, 32)
	if _ao != null:
		_ao.set("samples", _ao_samples)
	if _samples_value != null:
		_samples_value.text = "%d" % _ao_samples


func _on_sun_strength_changed(value: float) -> void:
	_sun_strength = clampf(value, 0.0, 1.0)
	if _ao_supported:
		if _sun_strength > 0.0 and not _sun_enabled:
			_sun_enabled = true
		elif _sun_strength <= 0.0 and _sun_enabled:
			_sun_enabled = false
		if _ao != null:
			_ao.set("active", true)
			_ao.set("sun_strength", _effective_sun_strength())
	_sync_hud_state()


func _on_sun_angle_changed(value: float) -> void:
	_sun_angle = clampf(value, 0.0, 10.0)
	if _ao != null:
		_ao.set("sun_angle", _sun_angle)
	if _sun_angle_value != null:
		_sun_angle_value.text = "%.1f°" % _sun_angle


func _on_sun_samples_changed(value: float) -> void:
	_sun_samples = clampi(int(roundf(value)), 1, 8)
	if _ao != null:
		_ao.set("sun_samples", _sun_samples)
	if _sun_samples_value != null:
		_sun_samples_value.text = "%d" % _sun_samples


func _build_hud() -> void:
	var hud: CanvasLayer = CanvasLayer.new()
	hud.name = "HudLayer"
	add_child(hud)

	# Top-left compact translucent control card sized to avoid overlap at 640x640.
	var card: PanelContainer = PanelContainer.new()
	card.position = Vector2(12.0, 12.0)
	card.custom_minimum_size = Vector2(228.0, 0.0)
	card.add_theme_stylebox_override("panel", _make_glass_style(8, 9, 7))
	hud.add_child(card)

	var vbox: VBoxContainer = VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 4)
	card.add_child(vbox)

	# Header row: title + Motion pause toggle.
	var header: HBoxContainer = HBoxContainer.new()
	header.add_theme_constant_override("separation", 6)
	vbox.add_child(header)

	var title: Label = Label.new()
	title.text = "Ray-Traced Lighting"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.add_theme_font_size_override("font_size", 12)
	title.add_theme_color_override("font_color", Color(0.96, 0.94, 0.90))
	header.add_child(title)

	_pause_button = _make_pill_button("LIVE", 54.0)
	_pause_button.tooltip_text = "Pause or resume moving objects (P)"
	_pause_button.pressed.connect(_toggle_motion)
	header.add_child(_pause_button)

	vbox.add_child(_make_divider(0.14))

	# Ambient Occlusion section (Space).
	var ao_row: Array[Control] = _add_toggle_header(vbox, "Ambient Occlusion (Space)", "ON")
	_ao_button = ao_row[1] as Button
	_ao_button.tooltip_text = "Toggle ray-traced ambient occlusion (Space). Leaves sunlight shadows independent."
	_ao_button.pressed.connect(_toggle_ao)

	_ao_controls = VBoxContainer.new()
	_ao_controls.add_theme_constant_override("separation", 2)
	vbox.add_child(_ao_controls)

	var r_row: Array[Control] = _add_slider_row(_ao_controls, "Radius", 0.20, 3.00, 0.05, _ao_radius)
	_radius_slider = r_row[0] as HSlider
	_radius_value = r_row[1] as Label
	_radius_slider.tooltip_text = "Ambient occlusion search radius in meters"
	_radius_slider.value_changed.connect(_on_radius_changed)

	var s_row: Array[Control] = _add_slider_row(_ao_controls, "Strength", 0.0, 1.0, 0.05, _ao_strength)
	_strength_slider = s_row[0] as HSlider
	_strength_value = s_row[1] as Label
	_strength_slider.tooltip_text = "Ambient occlusion darkening intensity (0 disables AO)"
	_strength_slider.value_changed.connect(_on_strength_changed)

	var n_row: Array[Control] = _add_slider_row(_ao_controls, "Samples", 1.0, 32.0, 1.0, float(_ao_samples))
	_samples_slider = n_row[0] as HSlider
	_samples_value = n_row[1] as Label
	_samples_slider.tooltip_text = "AO rays per pixel"
	_samples_slider.value_changed.connect(_on_samples_changed)

	vbox.add_child(_make_divider(0.10))

	# Sunlight Ray Shadows section (S).
	var sun_row: Array[Control] = _add_toggle_header(vbox, "Sunlight Shadows (S)", "ON")
	_sun_button = sun_row[1] as Button
	_sun_button.tooltip_text = "Toggle ray-traced shadows from KeyLight (S). Raster shadows stay off while RT is supported."
	_sun_button.pressed.connect(_toggle_sun)

	_sun_controls = VBoxContainer.new()
	_sun_controls.add_theme_constant_override("separation", 2)
	vbox.add_child(_sun_controls)

	var sun_str_row: Array[Control] = _add_slider_row(_sun_controls, "Strength", 0.0, 1.0, 0.01, _sun_strength)
	_sun_strength_slider = sun_str_row[0] as HSlider
	_sun_strength_value = sun_str_row[1] as Label
	_sun_strength_slider.tooltip_text = "Ray-traced sunlight shadow opacity (0 disables sun shadows)"
	_sun_strength_slider.value_changed.connect(_on_sun_strength_changed)

	var sun_ang_row: Array[Control] = _add_slider_row(_sun_controls, "Angle", 0.0, 10.0, 0.1, _sun_angle)
	_sun_angle_slider = sun_ang_row[0] as HSlider
	_sun_angle_value = sun_ang_row[1] as Label
	_sun_angle_slider.tooltip_text = "Sun angular radius in degrees (0.0° = hard shadow, higher = softer penumbra)"
	_sun_angle_slider.value_changed.connect(_on_sun_angle_changed)

	var sun_smp_row: Array[Control] = _add_slider_row(_sun_controls, "Samples", 1.0, 8.0, 1.0, float(_sun_samples))
	_sun_samples_slider = sun_smp_row[0] as HSlider
	_sun_samples_value = sun_smp_row[1] as Label
	_sun_samples_slider.tooltip_text = "Shadow rays per pixel toward the sun disc"
	_sun_samples_slider.value_changed.connect(_on_sun_samples_changed)

	vbox.add_child(_make_divider(0.10))

	var gi_row := _add_toggle_header(vbox, "Diffuse GI (G)", "ON")
	_gi_button = gi_row[1] as Button
	_gi_button.tooltip_text = "Toggle bounced light. Look for orange light on the rocks above the lava."
	_gi_button.pressed.connect(_toggle_gi)

	var refl_row: Array[Control] = _add_toggle_header(vbox, "Reflections (F)", "ON")
	_reflection_button = refl_row[1] as Button
	_reflection_button.tooltip_text = "Toggle ray-traced reflections on smooth surfaces (F). Watch the obsidian or the courtyard floor."
	_reflection_button.pressed.connect(_toggle_reflections)
	var offscreen_row := _add_toggle_header(vbox, "Off-screen hits (O)", "ON")
	_offscreen_button = offscreen_row[1] as Button
	_offscreen_button.tooltip_text = "Switch to the courtyard (B) and look for the overhead lights reflected in the floor."
	_offscreen_button.pressed.connect(_toggle_offscreen)

	# Temporal Denoising toggle (T).
	var temp_row: Array[Control] = _add_toggle_header(vbox, "Temporal Denoise (T)", "ON")
	_temporal_button = temp_row[1] as Button
	_temporal_button.tooltip_text = "Toggle temporal reprojection and accumulation denoising (T)"
	_temporal_button.pressed.connect(_toggle_temporal)

	_status_notice = Label.new()
	var reason: String = str(_ao.call(&"support_message")) if (_ao != null and _ao.has_method("support_message")) else "Hardware ray queries unavailable."
	_status_notice.text = "%s Raster sun shadows remain active." % reason
	_status_notice.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status_notice.add_theme_font_size_override("font_size", 10)
	_status_notice.add_theme_color_override("font_color", Color(0.95, 0.56, 0.48))
	_status_notice.visible = false
	vbox.add_child(_status_notice)

	# Top-right compact FPS pill.
	var fps_panel: PanelContainer = PanelContainer.new()
	fps_panel.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	fps_panel.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	fps_panel.offset_left = -78.0
	fps_panel.offset_top = 12.0
	fps_panel.offset_right = -12.0
	fps_panel.offset_bottom = 36.0
	fps_panel.add_theme_stylebox_override("panel", _make_glass_style(6, 8, 4))
	hud.add_child(fps_panel)

	_fps_label = Label.new()
	_fps_label.text = "-- FPS"
	_fps_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_fps_label.add_theme_font_size_override("font_size", 11)
	_fps_label.add_theme_color_override("font_color", Color(0.86, 0.90, 0.94))
	fps_panel.add_child(_fps_label)

	# Bottom-center compact hint bar sized to fit cleanly within 640px width.
	var hint_panel: PanelContainer = PanelContainer.new()
	hint_panel.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	hint_panel.grow_horizontal = Control.GROW_DIRECTION_BOTH
	hint_panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	hint_panel.offset_left = 0.0
	hint_panel.offset_right = 0.0
	hint_panel.offset_top = -12.0
	hint_panel.offset_bottom = -12.0
	hint_panel.add_theme_stylebox_override("panel", _make_glass_style(6, 10, 5))
	hud.add_child(hint_panel)

	_hint_label = Label.new()
	_hint_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_hint_label.add_theme_font_size_override("font_size", 10)
	_hint_label.add_theme_color_override("font_color", Color(0.86, 0.88, 0.91, 0.94))
	hint_panel.add_child(_hint_label)


func _make_divider(alpha: float) -> ColorRect:
	var divider: ColorRect = ColorRect.new()
	divider.custom_minimum_size = Vector2(0.0, 1.0)
	divider.color = Color(1.0, 1.0, 1.0, alpha)
	return divider


func _add_toggle_header(parent: VBoxContainer, caption: String, initial_state: String) -> Array[Control]:
	var row: HBoxContainer = HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	parent.add_child(row)

	var label: Label = Label.new()
	label.text = caption
	label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	label.add_theme_font_size_override("font_size", 10)
	label.add_theme_color_override("font_color", Color(0.90, 0.93, 0.96))
	row.add_child(label)

	var btn: Button = _make_pill_button(initial_state, 48.0)
	row.add_child(btn)

	var out: Array[Control] = [label, btn]
	return out


func _add_slider_row(
	parent: VBoxContainer,
	caption: String,
	min_val: float,
	max_val: float,
	step_val: float,
	initial_val: float
) -> Array[Control]:
	var row: HBoxContainer = HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	parent.add_child(row)

	var label: Label = Label.new()
	label.text = caption
	label.custom_minimum_size = Vector2(50.0, 0.0)
	label.add_theme_font_size_override("font_size", 10)
	label.add_theme_color_override("font_color", Color(0.76, 0.80, 0.85))
	row.add_child(label)

	var slider: HSlider = HSlider.new()
	slider.min_value = min_val
	slider.max_value = max_val
	slider.step = step_val
	slider.value = initial_val
	slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	slider.focus_mode = Control.FOCUS_NONE
	row.add_child(slider)

	var readout: Label = Label.new()
	readout.custom_minimum_size = Vector2(38.0, 0.0)
	readout.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	readout.add_theme_font_size_override("font_size", 10)
	readout.add_theme_color_override("font_color", Color(0.95, 0.94, 0.90))
	row.add_child(readout)

	var out: Array[Control] = [slider, readout]
	return out


func _make_glass_style(radius: int, pad_x: int, pad_y: int) -> StyleBoxFlat:
	var box: StyleBoxFlat = StyleBoxFlat.new()
	box.bg_color = Color(0.08, 0.10, 0.14, 0.78)
	box.border_color = Color(1.0, 1.0, 1.0, 0.14)
	box.set_border_width_all(1)
	box.set_corner_radius_all(radius)
	box.content_margin_left = float(pad_x)
	box.content_margin_right = float(pad_x)
	box.content_margin_top = float(pad_y)
	box.content_margin_bottom = float(pad_y)
	return box


func _make_pill_button(caption: String, min_width: float = 48.0) -> Button:
	var btn: Button = Button.new()
	btn.text = caption
	btn.focus_mode = Control.FOCUS_NONE
	btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	btn.add_theme_font_size_override("font_size", 10)
	btn.custom_minimum_size = Vector2(min_width, 19.0)
	return btn


func _style_pill_button(btn: Button, bg: Color, text_color: Color) -> void:
	var normal: StyleBoxFlat = StyleBoxFlat.new()
	normal.bg_color = bg
	normal.set_corner_radius_all(4)
	normal.content_margin_left = 6.0
	normal.content_margin_right = 6.0
	normal.content_margin_top = 1.0
	normal.content_margin_bottom = 1.0

	var hover: StyleBoxFlat = normal.duplicate() as StyleBoxFlat
	hover.bg_color = bg.lightened(0.12)

	var pressed: StyleBoxFlat = normal.duplicate() as StyleBoxFlat
	pressed.bg_color = bg.darkened(0.10)

	btn.add_theme_stylebox_override("normal", normal)
	btn.add_theme_stylebox_override("hover", hover)
	btn.add_theme_stylebox_override("pressed", pressed)
	btn.add_theme_stylebox_override("disabled", normal)
	btn.add_theme_color_override("font_color", text_color)
	btn.add_theme_color_override("font_hover_color", text_color)
	btn.add_theme_color_override("font_pressed_color", text_color)
	btn.add_theme_color_override("font_disabled_color", text_color)


func _sync_hud_state() -> void:
	if _radius_value != null:
		_radius_value.text = "%.2fm" % _ao_radius
	if _strength_value != null:
		_strength_value.text = "%.2f" % _ao_strength
	if _samples_value != null:
		_samples_value.text = "%d" % _ao_samples
	if _sun_strength_value != null:
		_sun_strength_value.text = "%.2f" % _sun_strength
	if _sun_angle_value != null:
		_sun_angle_value.text = "%.1f°" % _sun_angle
	if _sun_samples_value != null:
		_sun_samples_value.text = "%d" % _sun_samples

	if _ao_button != null:
		if not _ao_supported:
			_ao_button.text = "N/A"
			_ao_button.disabled = true
			_style_pill_button(_ao_button, Color(0.45, 0.22, 0.22, 0.85), Color(0.98, 0.82, 0.80))
		elif _ao_enabled:
			_ao_button.text = "ON"
			_ao_button.disabled = false
			_style_pill_button(_ao_button, Color(0.24, 0.56, 0.52, 0.92), Color(0.97, 0.99, 0.98))
		else:
			_ao_button.text = "OFF"
			_ao_button.disabled = false
			_style_pill_button(_ao_button, Color(0.26, 0.29, 0.34, 0.88), Color(0.80, 0.83, 0.88))

	if _sun_button != null:
		if not _ao_supported:
			_sun_button.text = "RASTER"
			_sun_button.disabled = true
			_style_pill_button(_sun_button, Color(0.46, 0.34, 0.22, 0.88), Color(0.96, 0.88, 0.78))
		elif _sun_enabled:
			_sun_button.text = "ON"
			_sun_button.disabled = false
			_style_pill_button(_sun_button, Color(0.68, 0.50, 0.22, 0.94), Color(0.99, 0.97, 0.92))
		else:
			_sun_button.text = "OFF"
			_sun_button.disabled = false
			_style_pill_button(_sun_button, Color(0.26, 0.29, 0.34, 0.88), Color(0.80, 0.83, 0.88))

	if _gi_button != null:
		_gi_button.disabled = not _ao_supported
		_gi_button.text = ("ON" if _gi_enabled else "OFF") if _ao_supported else "N/A"
		var tint := Color(0.65, 0.34, 0.18) if _gi_enabled and _ao_supported else Color(0.26, 0.29, 0.34)
		_style_pill_button(_gi_button, tint, Color.WHITE)

	if _offscreen_button:
		var available := _ao_supported and ClassDB.class_has_method(&"RtGeometry", &"snapshot_with_materials")
		_offscreen_button.disabled = not available or not _reflection_enabled
		var enabled := available and _reflection_enabled and bool(_ao.get("offscreen_reflections"))
		_offscreen_button.text = ("ON" if enabled else "OFF") if available else "N/A"
		_style_pill_button(_offscreen_button, Color(0.46, 0.34, 0.64) if enabled else Color(0.26, 0.29, 0.34), Color.WHITE)

	if _reflection_button != null:
		if not _ao_supported:
			_reflection_button.text = "N/A"
			_reflection_button.disabled = true
			_reflection_button.tooltip_text = "Ray-traced reflections unavailable on this renderer/GPU."
			_style_pill_button(_reflection_button, Color(0.45, 0.22, 0.22, 0.85), Color(0.98, 0.82, 0.80))
		elif _reflection_enabled:
			_reflection_button.text = "ON"
			_reflection_button.disabled = false
			_reflection_button.tooltip_text = "Toggle ray-traced reflections on smooth surfaces (F). Watch the obsidian or the courtyard floor."
			_style_pill_button(_reflection_button, Color(0.46, 0.34, 0.64, 0.94), Color(0.97, 0.95, 1.00))
		else:
			_reflection_button.text = "OFF"
			_reflection_button.disabled = false
			_reflection_button.tooltip_text = "Toggle ray-traced reflections on smooth surfaces (F). Watch the obsidian or the courtyard floor."
			_style_pill_button(_reflection_button, Color(0.26, 0.29, 0.34, 0.88), Color(0.80, 0.83, 0.88))

	if _temporal_button != null:
		if not _ao_supported:
			_temporal_button.text = "N/A"
			_temporal_button.disabled = true
			_style_pill_button(_temporal_button, Color(0.45, 0.22, 0.22, 0.85), Color(0.98, 0.82, 0.80))
		elif _temporal_enabled:
			_temporal_button.text = "ON"
			_temporal_button.disabled = false
			_style_pill_button(_temporal_button, Color(0.30, 0.46, 0.66, 0.92), Color(0.95, 0.98, 1.00))
		else:
			_temporal_button.text = "OFF"
			_temporal_button.disabled = false
			_style_pill_button(_temporal_button, Color(0.26, 0.29, 0.34, 0.88), Color(0.80, 0.83, 0.88))

	if _pause_button != null:
		if _motion_paused:
			_pause_button.text = "PAUSED"
			_style_pill_button(_pause_button, Color(0.64, 0.42, 0.26, 0.92), Color(0.99, 0.95, 0.90))
		else:
			_pause_button.text = "LIVE"
			_style_pill_button(_pause_button, Color(0.24, 0.32, 0.42, 0.88), Color(0.88, 0.92, 0.96))

	var sliders_editable: bool = _ao_supported
	if _radius_slider != null:
		_radius_slider.editable = sliders_editable
	if _strength_slider != null:
		_strength_slider.editable = sliders_editable
	if _samples_slider != null:
		_samples_slider.editable = sliders_editable
	if _sun_strength_slider != null:
		_sun_strength_slider.editable = sliders_editable
	if _sun_angle_slider != null:
		_sun_angle_slider.editable = sliders_editable
	if _sun_samples_slider != null:
		_sun_samples_slider.editable = sliders_editable

	if _ao_controls != null:
		_ao_controls.modulate = Color(1.0, 1.0, 1.0, 1.0 if (_ao_supported and _ao_enabled) else 0.52)
	if _sun_controls != null:
		_sun_controls.modulate = Color(1.0, 1.0, 1.0, 1.0 if (_ao_supported and _sun_enabled) else 0.52)

	if _status_notice != null:
		_status_notice.visible = not _ao_supported

	if _hint_label != null:
		if _ao_supported:
			_hint_label.text = "G  Bounce light    F  Reflections    B  Switch scene    H  Hide controls\nSpace AO  |  S Sun  |  T Temporal  |  P Pause  |  Drag Orbit  |  Scroll Zoom  |  R Reset"
		else:
			_hint_label.text = "Raster shadows     B  Switch scene     H  Hide controls\nP Pause  |  Drag Orbit  |  Scroll Zoom  |  R Reset"
