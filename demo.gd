extends Node3D

const SIZE := 384
const SPAN := 2.6
var rt := RtGeometry.new()
var texture: ImageTexture
var preview := TextureRect.new()
var status: Label
var angle := 0.0
var moving := true
var pan := Vector2.ZERO
var zoom := 1.0

func _ready() -> void:
	var background := ColorRect.new()
	background.color = Color("091222")
	background.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(background)
	preview.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	preview.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	preview.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	preview.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	var material := ShaderMaterial.new()
	material.shader = preload("res://depth.gdshader")
	preview.material = material
	add_child(preview)
	add_label("Distance from camera     /     Mint is near, purple is far, navy is empty", Vector2(22, 18), Color("5ff0d7"))
	status = add_label("", Vector2(22, 46), Color.WHITE)
	if not rt.is_supported():
		status.text = "Hardware ray queries unavailable. Use Vulkan Forward+."
		set_process(false)
		return
	add_label("Space   Pause motion      Drag   Pan      Wheel   Zoom      R   Reset", Vector2(22, 590), Color("bacada"))

func add_label(caption: String, pos: Vector2, tint: Color) -> Label:
	var label := Label.new()
	label.text = caption
	label.position = pos
	label.modulate = tint
	label.add_theme_font_size_override("font_size", 15)
	label.add_theme_color_override("font_shadow_color", Color.BLACK)
	add_child(label)
	return label

func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_SPACE:
			moving = not moving
		elif event.keycode == KEY_R:
			pan = Vector2.ZERO
			zoom = 1.0
			angle = 0.0
	elif event is InputEventMouseMotion and event.button_mask & MOUSE_BUTTON_MASK_LEFT:
		var viewport_size := get_viewport().get_visible_rect().size
		pan += event.relative * Vector2(-1, 1) * SPAN / (zoom * minf(viewport_size.x, viewport_size.y))
	elif event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			zoom = minf(zoom * 1.12, 5.0)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			zoom = maxf(zoom / 1.12, 0.4)

func _process(delta: float) -> void:
	if moving:
		angle += delta * 0.65
	$Ring.rotation = Vector3(0.85 + 0.5 * sin(angle), angle, 0.2)
	var origin := Vector3(pan.x, pan.y, 4)
	var depth: PackedFloat32Array = rt.trace_depth(self, origin, SPAN / zoom, SIZE)
	if depth.is_empty():
		status.text = "Trace failed. See the Godot log."
		set_process(false)
		return
	var image := Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_RF, depth.to_byte_array())
	if texture == null:
		texture = ImageTexture.create_from_image(image)
		preview.texture = texture
	else:
		texture.update(image)
	var stats: PackedInt64Array = rt.cache_stats()
	status.text = "%d × %d     /     Builds     Shader %d     Mesh %d     Scene %d     Buffer %d" % [
		SIZE, SIZE, stats[0], stats[1], stats[2], stats[3]]
