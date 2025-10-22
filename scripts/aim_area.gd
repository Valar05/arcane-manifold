extends Sprite2D

@export
var touch_radius := 256
var is_pressed = false
var touch_index = -1
signal aim_area_touched(touch_pos)
signal aim_area_released()

func _input(event: InputEvent):
	if event is InputEventScreenTouch and event.pressed:
		var touch_pos = event.position
		if (touch_pos - global_position).length() <= touch_radius:
			is_pressed = true
			touch_index = event.index
			print("Touched inside aim area")
			# Handle the touch event here
			# For example, you might want to emit a signal or call a function
			emit_signal("aim_area_touched", touch_pos)
	if event is InputEventScreenTouch and !event.pressed:
		if is_pressed:
			is_pressed = false
			emit_signal("aim_area_released")
