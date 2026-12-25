extends Node3D

func _ready() -> void:
	var rt := RtGeometry.new()
	var label := Label.new()
	add_child(label)
	if not rt.is_supported():
		label.text = "Hardware ray queries unavailable. Use Vulkan Forward+ on an RT-capable GPU."
		return
	var depth: PackedFloat32Array = rt.trace_depth(self, Vector3(0, 0, 4), 2.5, 512)
	if depth.is_empty():
		label.text = "Trace failed. See the Godot log."
		return
	var image := Image.create_empty(512, 512, false, Image.FORMAT_RGBA8)
	for y in 512:
		for x in 512:
			var d: float = depth[y * 512 + x]
			var color := Color("091222")
			if d >= 0:
				color = Color("5ff0d7").lerp(Color("49308c"), clampf((d - 3.0) / 2.0, 0, 1))
			image.set_pixel(x, y, color)
	var preview := TextureRect.new()
	preview.texture = ImageTexture.create_from_image(image)
	preview.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(preview)
	label.move_to_front()
	label.position = Vector2(18, 14)
	label.text = "Hardware ray queries    /    512 × 512    /    Depth"
