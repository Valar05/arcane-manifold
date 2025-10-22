extends Node3D

@export var deg_per_sec: float = 360.0

# Called when the node enters the scene tree for the first time.
func _ready() -> void:
	pass # Replace with function body.


# Called every frame. 'delta' is the elapsed time since the previous frame.
func _process(delta: float) -> void:
	# Rotate smoothly around Y axis
	rotate_y(deg_to_rad(deg_per_sec * delta))
