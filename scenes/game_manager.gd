extends WorldEnvironment

@export var melee_enemy : PackedScene
@export var player : Node3D
@export var spawn_radius : float = 15.0
@export var min_spawn_distance : float = 10.0
@export var spawn_height : float = 15.0
@export var spawn_interval : float = 7.0

var last_spawn_time : float = 0.0
var spawn_count = 1
var slow_factor = 0.0

# Called when the node enters the scene tree for the first time.
func _ready() -> void:
	last_spawn_time = Time.get_ticks_msec() / 1000.0
	last_spawn_time = -spawn_interval

# Called every frame. 'delta' is the elapsed time since the previous frame.
func _process(delta: float) -> void:
	var current_time = Time.get_ticks_msec() / 1000.0
	
	# Check if it's time to spawn a new enemy
	if current_time - last_spawn_time >= spawn_interval:
		for idx in range(spawn_count):
			spawn_melee_enemy()
		spawn_interval -= 0.5
		if spawn_interval < 2.0:
			spawn_interval = 7.0
			spawn_count += 1
		last_spawn_time = current_time

func spawn_melee_enemy() -> void:
	if not melee_enemy or not player:
		print("Cannot spawn enemy: missing melee_enemy scene or player reference")
		return
	
	# Generate random position in dome around player
	var spawn_position = _get_dome_spawn_position()
	slow_factor += 0.0001
	
	# Instantiate the enemy
	var new_enemy = melee_enemy.instantiate()
	new_enemy.global_position = spawn_position
	new_enemy.player = player  # Set player reference for the enemy
	
	# Add to scene
	get_tree().current_scene.add_child(new_enemy)
	print("Spawned melee enemy at position: ", spawn_position)

func _get_dome_spawn_position() -> Vector3:
	if not player:
		return Vector3.ZERO
	
	# Generate random spherical coordinates
	var theta = randf() * 2.0 * PI  # Azimuth angle (0 to 2π)
	var phi = randf() * PI * 0.5    # Polar angle (0 to π/2 for upper hemisphere only)
	
	# Ensure radius is between min_spawn_distance and spawn_radius
	var radius = min_spawn_distance + randf() * (spawn_radius - min_spawn_distance)
	
	# Convert spherical to cartesian coordinates
	var x = radius * sin(phi) * cos(theta)
	var y = radius * cos(phi)  # Y is up, only positive values (dome)
	var z = radius * sin(phi) * sin(theta)
	
	# Position relative to player
	var spawn_pos = Vector3(x, y, z)
	
	# Ensure Y is never below 0 (ground level)
	spawn_pos.y = max(spawn_pos.y, 0.0)
	
	# Clamp Y to max height
	spawn_pos.y = min(spawn_pos.y, spawn_height)
	
	return spawn_pos
