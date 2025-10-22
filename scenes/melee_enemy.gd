extends CharacterBody3D

# Enemy stats
@export var player: Node3D = null
@export var speed = 3.0
@export var melee_range = 3.0
@export var max_health = 20.0
@export var damage = 1.0
@export var attack_cooldown = 3.0
@export var attack_init = 0.77
@export var attack_end = 1.0
@export var gap_close_velocity = 60.0
@export var xp = 25
@export var blood_spatter : PackedScene
@export var impact_sound : AudioStream
@export var xp_orb : PackedScene
# Audio pooling
var audio_pool: Array[AudioStreamPlayer3D] = []
const AUDIO_POOL_SIZE: int = 4

# State machine
enum State {
	IDLE,
	DAMAGED,
	APPROACH,
	ATTACK,
	DEAD
}

var current_state: State = State.IDLE
var health: float
var last_attack_time: float = 0.0
var damaged_timer: float = 0.0
var damaged_duration: float = 0.5  # How long to stay in damaged state
var orig_attack_pos: Vector3
var target_attack_pos: Vector3
var hit_player = false
@onready var anim_player = $Firesolder/AnimationPlayer
@onready var hitbox = $Hitbox

# Called when the node enters the scene tree for the first time.
func _ready() -> void:
	health = max_health
	current_state = State.IDLE
	add_to_group("enemies")
	_initialize_audio_pool()
	print("Melee enemy initialized with health: ", health)

# Called every frame. 'delta' is the elapsed time since the previous frame.
func _process(delta: float) -> void:
	_update_state_machine(delta)

func _update_state_machine(delta: float) -> void:
	match current_state:
		State.IDLE:
			_state_idle(delta)
		State.DAMAGED:
			_state_damaged(delta)
		State.APPROACH:
			_state_approach(delta)
		State.ATTACK:
			_state_attack(delta)
		State.DEAD:
			_state_dead(delta)

# ────────────────────────────────────────────
# STATE FUNCTIONS
# ────────────────────────────────────────────

func _state_idle(delta: float) -> void:
	# Look for player within detection range
	_face_player()
	if player and _distance_to_player() > melee_range:
		_transition_to_state(State.APPROACH)
	else:
		if Time.get_ticks_msec() / 1000.0 - last_attack_time > attack_cooldown:
			_transition_to_state(State.ATTACK)
	# Could add idle animations, patrol behavior, etc. here

func _state_damaged(delta: float) -> void:
	damaged_timer -= delta
	# Flash red or play hurt animation here
	print("Enemy taking damage...")
	
	if damaged_timer <= 0.0:
		# Check if we should continue to approach or go back to idle
		if player and _distance_to_player() > melee_range:
			_transition_to_state(State.APPROACH)
		else:
			_transition_to_state(State.IDLE)

func _state_approach(delta: float) -> void:
	if not player:
		_transition_to_state(State.IDLE)
		return
	
	var distance = _distance_to_player()
	
	# Check if close enough to attack
	if distance <= melee_range:
		_transition_to_state(State.ATTACK)
		return
	
	# Move towards player
	var direction = (player.global_position - global_position).normalized()
	velocity = direction * speed
	move_and_slide()
	
	# Face the player manually (more reliable than look_at)
	_face_player()

func _state_attack(delta: float) -> void:
	if not player:
		_transition_to_state(State.IDLE)
		return
	var current_time = Time.get_ticks_msec() / 1000.0
	
	var distance = _distance_to_player()
	
	# If player moved out of melee range, go back to approaching
	if distance > melee_range and current_time - last_attack_time >= attack_cooldown:
		_transition_to_state(State.APPROACH)
		return
	# Calculate attack progress for easing
	var attack_elapsed = current_time - last_attack_time
	
	if attack_elapsed > attack_init and attack_elapsed < attack_end:
		# Calculate normalized progress between attack_init and attack_end (0 to 1)
		var progress = (attack_elapsed - attack_init) / (attack_end - attack_init)
		progress = clamp(progress, 0.0, 1.0)
		hitbox.monitoring = true
		# Apply ease-out curve (starts fast, slows down)
		var eased_progress = 1.0 - pow(1.0 - progress, 3.0)  # Cubic ease-out
		if hit_player == false:
			var hits = hitbox.get_overlapping_bodies()
			for hit in hits:
				if hit.is_in_group("player"):
					deal_damage()
		# Apply velocity with easing (starts strong, eases out)
		var max_velocity = gap_close_velocity
		var eased_velocity = max_velocity * (1.0 - eased_progress)
		
		velocity = basis.z * eased_velocity
		move_and_slide()
	else:
		hitbox.monitoring = false
		_face_player()
	# Face the player
	
	# Check if we can attack (cooldown)
	if current_time - last_attack_time >= attack_cooldown:
		_perform_attack()
		last_attack_time = current_time

func _state_dead(delta: float) -> void:
	# Play death animation, disable collision, etc.
	# Could fade out, play particle effects, etc.
	print("Enemy is dead")
	# Maybe queue_free() after death animation completes

# ────────────────────────────────────────────
# STATE TRANSITIONS AND HELPERS
# ────────────────────────────────────────────

func _transition_to_state(new_state: State) -> void:
	print("Transitioning from ", State.keys()[current_state], " to ", State.keys()[new_state])
	if new_state == State.IDLE || new_state == State.APPROACH:
		anim_player.play("Idle")
	current_state = new_state
	hitbox.monitoring = false
	
func _distance_to_player() -> float:
	if player:
		return global_position.distance_to(player.global_position)
	return INF

func _face_player() -> void:
	if not player:
		return
	
	# Calculate full 3D direction to player
	var player_pos = player.global_position
	var enemy_pos = global_position
	var direction = (player_pos - enemy_pos).normalized()
	
	if direction.length_squared() > 0.001:  # Avoid division by zero
		# Calculate Y rotation (yaw) - horizontal facing
		var target_yaw = atan2(direction.x, direction.z)
		
		# Calculate X rotation (pitch) - vertical facing
		var horizontal_distance = Vector2(direction.x, direction.z).length()
		var target_pitch = -atan2(direction.y, horizontal_distance)  # Negative for correct direction
		
		# Get current rotations
		var current_yaw = rotation.y
		var current_pitch = rotation.x
		
		# Calculate angle differences
		var yaw_diff = _angle_difference(target_yaw, current_yaw)
		var pitch_diff = _angle_difference(target_pitch, current_pitch)
		
		# Smoothly rotate towards target (adjust 5.0 for rotation speed)
		var rotation_speed = 5.0 * get_process_delta_time()
		rotation.y += yaw_diff * rotation_speed
		rotation.x += pitch_diff * rotation_speed

func _angle_difference(target: float, current: float) -> float:
	var diff = target - current
	# Normalize to [-PI, PI]
	while diff > PI:
		diff -= 2 * PI
	while diff < -PI:
		diff += 2 * PI
	return diff

func _perform_attack() -> void:
	if current_state == State.ATTACK:
		anim_player.play("Attack")
	print("Enemy attacks for ", damage, " damage!")
	hit_player = false
	_face_player()  # Use our reliable facing method
	
	# Here you would:
	# - Play attack animation
	# - Deal damage to player if they have a take_damage method
	# - Play attack sound

# ────────────────────────────────────────────
# AUDIO POOLING SYSTEM
# ────────────────────────────────────────────

func _initialize_audio_pool():
	print("Initializing enemy audio pool with ", AUDIO_POOL_SIZE, " players")
	for i in range(AUDIO_POOL_SIZE):
		var audio_player = AudioStreamPlayer3D.new()
		audio_player.stream = impact_sound
		audio_player.bus = "Sfx"
		audio_player.max_distance = 50.0
		audio_player.connect("finished", _return_audio_to_pool.bind(audio_player))
		call_deferred("add_child", audio_player)
		audio_pool.append(audio_player)
		print("Added enemy audio player ", i, " to pool")

func _get_pooled_audio() -> AudioStreamPlayer3D:
	for audio in audio_pool:
		if not audio.playing:
			return audio
	return null  # Pool exhausted

func _return_audio_to_pool(audio_player: AudioStreamPlayer3D):
	# Audio automatically stops when finished, no need to do anything
	print("Enemy audio returned to pool")

func play_impact_sound():
	var audio_player = _get_pooled_audio()
	if audio_player and impact_sound:
		audio_player.global_position = global_position
		audio_player.pitch_scale = Engine.time_scale
		audio_player.play()
		print("Playing enemy impact sound")
	else:
		print("No available audio player in enemy pool")

# ────────────────────────────────────────────
# PUBLIC INTERFACE
# ────────────────────────────────────────────

func take_damage(damage_amount: float, other_pos, other_dir) -> void:
	if is_dead():
		return
	health -= damage_amount
	print("Enemy took ", damage_amount, " damage. Health: ", health)
	
	# Play impact sound using pooled audio
	play_impact_sound()
	
	anim_player.stop()
	anim_player.play("Hurt")
	var spatter : Node3D = blood_spatter.instantiate()
	add_child(spatter)
	spatter.emitting = true
	spatter.global_position = other_pos + other_dir * 0.5
	if health <= 0:
		await die()
	else:
		# Go to damaged state
		damaged_timer = damaged_duration
		_transition_to_state(State.DAMAGED)

func die():
	$CollisionShape3D.disabled = true
	var xp_orb_spawn = xp_orb.instantiate()
	get_tree().get_current_scene().add_child(xp_orb_spawn)
	xp_orb_spawn.global_position = global_position + Vector3.UP
	xp_orb_spawn.player = player
	xp_orb_spawn.xp = xp
	anim_player.play("Die")
	_transition_to_state(State.DEAD)
	
	var death_slow = 0.8
	var slow_adjustment = get_tree().get_current_scene().slow_factor
	while death_slow > 0.0:
		Engine.time_scale = 1.0 - death_slow
		print (Engine.time_scale)
		death_slow -= 0.03 + slow_adjustment * Engine.time_scale
		await get_tree().physics_frame
	Engine.time_scale = 1.0
	await get_tree().create_timer(0.5).timeout
	queue_free()

func is_dead() -> bool:
	return current_state == State.DEAD

func deal_damage():
	hit_player = true
	player.take_damage(damage)
	# Play impact sound when hitting the player
	play_impact_sound()
