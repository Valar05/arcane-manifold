extends CharacterBody3D

# ─── Move constants
const WALK_SPEED: float = 1.5
const SPEED: float = 5.0
const JUMP_VELOCITY: float = 4.5
const GRAVITY: float = 9.8

# ─── Rotation tuning
const ALIGN_RATE_WORLD: float = 12.0

# ─── State
var dpad: Node = null
var is_moving := false
var double_jump := true
var jump_held := false
var time_since_hold := 0.0
var hold_duration := 0.0
var prev_hold_duration := 0.0
var anim_player
var _g_mul: float = 1.0
var time_last_touched: float = 0.0
var touch_traveled:  float = 0.0
var jump_button
var is_right_button_pushed := false
var attack_number = 0
var health = 0.0
var shield = 0

var is_firing := false
var fire_time = 0.0
var fire_modifier = 0.0
var is_blocking
var current_block
@onready var shield_aura = $ShieldAura

# ─── Camera / input
@export var sensitivity: float = 0.2
@export var idle_turn_interval: float = 1.0
@export var projectile : PackedScene
@export var nova : PackedScene
@export var blast_shot : AudioStream
@onready var jump_sound = $JumpSound
var camera_vector: Vector2 = Vector2.ZERO
var last_drag_pos: Vector2 = Vector2.ZERO
var camera: Camera3D = null

# ─── Projectile pooling
var projectile_pool: Array[Node3D] = []
const POOL_SIZE: int = 20

# ─── Audio pooling
var audio_pool: Array[AudioStreamPlayer3D] = []
const AUDIO_POOL_SIZE: int = 10

# ─── Movement helpers
var input: Vector2 = Vector2.ZERO
var move_accel: float = 0.0
const ACCEL_RATE: float = 0.3
var parry_time = 0.0
var parry_window = 0.5
var progressive_speed = 1.0
var xp_accumulated: int = 0
var current_level: int = 1
var orbit_radius: float = 3.0

@onready var player_stats : PlayerStats = PlayerStats.new()

# ─── Upgrades system
var upgrades_data: Array = []

@onready var bone_handler: Node = $Model
@onready var crosshair_anim = $CanvasLayer/Crosshair/AnimationPlayer

# ──────────────────────────────────────────
# Helpers

func _project_on_plane(v: Vector3, n: Vector3) -> Vector3:
	return v - n * v.dot(n)

func _basis_from_up_forward(up: Vector3, forward: Vector3) -> Basis:
	var u := up.normalized()
	var f := _project_on_plane(forward, u)
	if f.length_squared() < 1e-10:
		f = Vector3.FORWARD
	f = f.normalized()
	var r := f.cross(u)
	if r.length_squared() < 1e-10:
		r = u.cross(Vector3(1,0,0))
		if r.length_squared() < 1e-10:
			r = u.cross(Vector3(0,0,1))
	return Basis(r.normalized(), u, -f).orthonormalized()

func _slerp_body_to_basis(target: Basis, rate: float, delta: float) -> void:
	var q_from := Quaternion(global_transform.basis).normalized()
	var q_to := Quaternion(target).normalized()
	var q := q_from.slerp(q_to, clamp(delta * rate, 0.0, 1.0))
	global_transform.basis = Basis(q).orthonormalized()

# ──────────────────────────────────────────

func _ready() -> void:
	dpad = $"../DPad"
	camera = $Model/Armature/Skeleton3D/Head/Camera3D
	anim_player = $Model/AnimationPlayer
	anim_player.play("Idle")
	add_to_group("player")
	jump_button = $CanvasLayer/JumpButton
	$CanvasLayer/AimArea.connect("aim_area_touched",on_aim_area_touched)
	$CanvasLayer/AimArea.connect("aim_area_released", on_aim_area_released)
	$CanvasLayer/ShieldIcon.connect("block_area_touched", on_block_area_touched)
	$CanvasLayer/ShieldIcon.connect("block_area_released", on_block_area_released)
	
	current_block = player_stats.max_block
	
	health = player_stats.max_health
	# Initialize pools
	_initialize_projectile_pool()
	_initialize_audio_pool()
	
	# Load upgrades data
	_load_upgrades_data()

func _process(delta: float) -> void:
	set_projectile_targets()
	var fire_rate = player_stats.fire_rate * progressive_speed
	if is_firing and fire_time + fire_modifier + fire_rate <= Time.get_ticks_msec() / 1000.0:
		fire()
	var alpha = shield_aura.get_surface_override_material(0).get("shader_parameter/alpha")
	print("alpha is " + str(alpha))
	if is_blocking:
		alpha = lerp(alpha, current_block / player_stats.max_block, 15 * delta)
		shield_aura.get_surface_override_material(0).set("shader_parameter/alpha", alpha)
	else:
		alpha = lerp(alpha, 0.0, 5*delta)
		current_block = min(player_stats.max_block, current_block + delta)
		shield_aura.get_surface_override_material(0).set("shader_parameter/alpha", alpha)

func set_projectile_targets():
	
	var target = global_position + Vector3.UP * 1.5 if is_blocking else raycast_forward()
	for proj in projectile_pool:
		# set target to whatever raycast hits
		if proj.visible and not proj.is_impacting:
			if target:
				proj.target = target
				if is_blocking:
					proj.is_returning_to_player = true
				else:
					proj.is_returning_to_player = false

func raycast_forward() -> Vector3:
	if not camera:
		return Vector3.ZERO
	
	var space_state = get_world_3d().direct_space_state
	var forward_dir = -camera.global_basis.z
	var ray_start = camera.global_position
	var ray_end = ray_start + forward_dir * 1000.0  # Cast ray 1000 units forward
	
	var query = PhysicsRayQueryParameters3D.create(ray_start, ray_end)
	
	# Exclude player and all projectiles
	var exclude_list = [self]
	for proj in projectile_pool:
		exclude_list.append(proj)
	query.exclude = exclude_list
	
	var result = space_state.intersect_ray(query)
	if result.has("position"):
		return result.position
	
	return Vector3.ZERO

func fire():
	anim_player.stop()
	anim_player.play("Fire")
	fire_time = Time.get_ticks_msec() / 1000.0
	crosshair_anim.stop()
	crosshair_anim.play("fire")
	bone_handler.shake_camera(0.75, 0.25)
	bone_handler.anim_turn = false
	# Play blast shot sound
	var audio_player = _get_pooled_audio()
	if audio_player:
		audio_player.bus = "Sfx"
		audio_player.global_position = camera.global_position
		audio_player.pitch_scale = (1.0 + sin(Time.get_ticks_msec() / 1000.0 * 5) * 0.1) * Engine.time_scale
		audio_player.play()
		print("Playing blast shot sound")
	else:
		print("No available audio players in pool")
	
	progressive_speed = max( max(0.05, pow(player_stats.progressive_speed,10)), progressive_speed * player_stats.progressive_speed)
	for projs in range(player_stats.total_projectiles):
		var new_projectile = await _get_pooled_projectile()
		if new_projectile:
			set_projectile_stats(new_projectile)
	fire_modifier = 0.0

func set_projectile_stats(new_projectile):

	# Reset projectile state completely
	if new_projectile.has_method("reset_projectile"):
		new_projectile.reset_projectile()
	new_projectile.visible = true
	new_projectile._cam = camera
	new_projectile.shooter = self  # Set the shooter to this player
	new_projectile.scale = Vector3.ONE
	new_projectile.shoot()
	new_projectile.damage = player_stats.proj_damage + (player_stats.initial_damage if fire_modifier < 0.0 else 0.0)
	new_projectile.explosion_damage = player_stats.proj_damage * player_stats.explosion_ratio
	new_projectile.speed = player_stats.proj_speed
	new_projectile.lifetime = player_stats.proj_lifetime
	new_projectile.explosion_radius = player_stats.explosion_radius
	new_projectile.is_returning_to_player = false
	# Set transform - use complete transform assignment
	var forward_dir = -camera.global_basis.z
	
	# Apply projectile spread from player_stats
	if player_stats.proj_spread > 0.0:
		# Create random angles within the spread cone
		var spread_angle = player_stats.proj_spread * PI / 180.0  # Convert degrees to radians
		var random_pitch = randf_range(-spread_angle, spread_angle)
		var random_yaw = randf_range(-spread_angle, spread_angle)
		
		# Apply rotation to forward direction
		var spread_basis = Basis()
		spread_basis = spread_basis.rotated(camera.global_basis.x, random_pitch)  # Pitch
		spread_basis = spread_basis.rotated(camera.global_basis.y, random_yaw)    # Yaw
		
		forward_dir = spread_basis * forward_dir
	
	var spawn_pos = camera.global_position + forward_dir * 0.25  # Spawn 0.25 units in front
	
	# Create basis with the spread-modified forward direction
	var projectile_basis = camera.global_basis
	projectile_basis.z = forward_dir.normalized()
	projectile_basis.x = projectile_basis.y.cross(projectile_basis.z).normalized()
	projectile_basis.y = projectile_basis.z.cross(projectile_basis.x).normalized()
	
	# Set the complete global transform
	new_projectile.global_transform = Transform3D(projectile_basis, spawn_pos)
	return new_projectile
# ─── Projectile Pool Management ───
func _initialize_projectile_pool():
	
	for i in range(POOL_SIZE):
		var proj = projectile.instantiate()
		
		# Add to scene FIRST, then make invisible
		get_parent().add_child.call_deferred(proj)
		
		# Now make it invisible for pooling
		proj.visible = false
		proj.set_process(true)
		
		# Connect the return signal
		if proj.has_signal("return_to_pool"):
			proj.connect("return_to_pool", _return_projectile_to_pool)
		
		projectile_pool.append(proj)

func _get_pooled_projectile() -> Node3D:
	for proj in projectile_pool:
		if not proj.visible and not proj.is_orbiting:
			return proj
	_initialize_projectile_pool()
	await get_tree().process_frame
	return await _get_pooled_projectile()

func _return_projectile_to_pool(projectile_node: Node3D):
	# Reset projectile state when returning to pool
	if projectile_node.has_method("reset_projectile"):
		projectile_node.reset_projectile()
	projectile_node.visible = false
	print("Projectile returned to pool")

# ─── Audio Pool Management ───
func _initialize_audio_pool():
	print("Initializing audio pool with ", AUDIO_POOL_SIZE, " audio players")
	for i in range(AUDIO_POOL_SIZE):
		var audio_player = AudioStreamPlayer3D.new()
		audio_player.stream = blast_shot
		audio_player.autoplay = false
		# Connect the finished signal to return to pool
		audio_player.connect("finished", _return_audio_to_pool.bind(audio_player))
		add_child(audio_player)
		audio_pool.append(audio_player)
		print("Added audio player ", i, " to pool")

func _get_pooled_audio() -> AudioStreamPlayer3D:
	for audio in audio_pool:
		if not audio.playing:
			return audio
	return null  # Pool exhausted

func _return_audio_to_pool(audio_player: AudioStreamPlayer3D):
	# Audio automatically stops when finished, no need to do anything
	print("Audio returned to pool")

# ─── Upgrades System ───
func _load_upgrades_data():
	var file_path = "res://data/upgrades.json"
	
	if not FileAccess.file_exists(file_path):
		print("Upgrades file not found: ", file_path)
		return
	
	var file = FileAccess.open(file_path, FileAccess.READ)
	if file == null:
		print("Failed to open upgrades file: ", file_path)
		return
	
	var json_text = file.get_as_text()
	file.close()
	
	var json = JSON.new()
	var parse_result = json.parse(json_text)
	
	if parse_result != OK:
		print("Failed to parse upgrades JSON: ", json.get_error_message())
		return
	
	upgrades_data = json.data
	print("Loaded ", upgrades_data.size(), " upgrades from ", file_path)
	
	# Print upgrade names for debugging
	for upgrade in upgrades_data:
		print("Available upgrade: ", upgrade.name)

func get_upgrade_by_name(upgrade_name: String) -> Dictionary:
	for upgrade in upgrades_data:
		if upgrade.name == upgrade_name:
			return upgrade
	return {}  # Return empty dictionary if not found

func get_random_upgrade() -> Dictionary:
	if upgrades_data.is_empty():
		print("No upgrades available - upgrades_data is empty")
		return {}
	
	var random_index = randi() % upgrades_data.size()
	var selected_upgrade = upgrades_data[random_index]
	print("Selected random upgrade: ", selected_upgrade.name)
	return selected_upgrade

func _physics_process(delta: float) -> void:
	if position.y < -100:
		get_tree().reload_current_scene()
	is_right_button_pushed = false
	# Input
	if dpad and "input_vector" in dpad:
		input = dpad.input_vector
	else:
		input = Vector2.ZERO

	is_moving = input.length() > 0.1
	var on_floor := is_on_floor()

	# Orientation: upright to world, keep yaw
	var cur_forward := -global_transform.basis.z
	var upright_basis := _basis_from_up_forward(Vector3.UP, cur_forward)
	_slerp_body_to_basis(upright_basis, ALIGN_RATE_WORLD, delta)

	# Ground locomotion
	var move_speed := (SPEED if input.length() > 0.5 else WALK_SPEED)
	if is_moving:
		if bone_handler and "face_forward_step" in bone_handler:
			bone_handler.face_forward_step(delta)
		move_accel = min(move_accel + delta / ACCEL_RATE, 1.0)
	else:
		move_accel = max(move_accel - delta * 2.0, 0.0)

	var yaw := global_transform.basis.get_euler().y
	var fwd := -Vector3(sin(yaw), 0.0, cos(yaw)).normalized()
	var right := Vector3(-cos(yaw), 0.0, sin(yaw)).normalized()
	var desired_vel: Vector3 = (fwd * input.y + right * input.x).normalized() * move_speed * move_accel
	velocity.x = lerp(velocity.x, desired_vel.x, delta * 10.0)
	velocity.z = lerp(velocity.z, desired_vel.z, delta * 10.0)

	# Gravity (ground/air)
	if jump_held:
		time_since_hold = Time.get_ticks_msec() / 1000.0
		hold_duration += delta


	var jump_grace: float = 1.0
	var jump_low_g: float = 0.1
	var jump_time: float = Time.get_ticks_msec() / 1000.0 - time_since_hold
	if velocity.y <= 0.0 and prev_hold_duration > 0.25:
		if jump_time < jump_grace:
			var t: float = clamp(jump_time / jump_grace, 0.0, 1.0)
			var ease_val: float = t * t * (3.0 - 2.0 * t)
			_g_mul = lerp(jump_low_g, 1.0, ease_val)
		else:
			_g_mul = 1.0
	else:
		_g_mul = lerp(_g_mul, 1.0, delta * 8.0)

	if not on_floor:
		velocity.y -= GRAVITY * delta * _g_mul
		if jump_held:
			velocity.y += GRAVITY * 0.8 * delta

	# Single move_and_slide per frame
	move_and_slide()

func _is_touch_inside_button(button: TouchScreenButton, global_point: Vector2) -> bool:
	if button and button.shape:
		var local_point = button.to_local(global_point)
		return button.shape.point_is_inside(local_point)
	return false

# ─── Input
func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventScreenDrag and event.position.x > get_viewport().get_visible_rect().size.x / 2.0:
		touch_traveled += (event.position - last_drag_pos).length()
		if (event.position - last_drag_pos).length() > 10:
			camera_vector = event.screen_relative
			last_drag_pos = event.position
		else:
			camera_vector = Vector2.ZERO
	elif event is InputEventScreenTouch and not event.pressed:
		camera_vector = Vector2.ZERO
		if Time.get_ticks_msec() / 1000.0 - time_last_touched < 0.3 && touch_traveled < 100:
			attack()
	elif event is InputEventScreenTouch and event.pressed:
		if not is_right_button_pushed:
			time_last_touched = Time.get_ticks_msec() / 1000.0
			touch_traveled = 0.0

func attack():
	attack_number = (attack_number + 1) % 6
	#anim_player.play("Armature|Swing" + str(attack_number))

func _on_jump_button_pressed() -> void:
	is_right_button_pushed = true
	jump_sound.play()
	jump_held = true
	prev_hold_duration = 0.0
	if is_on_floor():
		velocity.y = JUMP_VELOCITY
		double_jump = true
	elif double_jump:
		velocity.y = JUMP_VELOCITY
		double_jump = false

func _on_jump_button_released() -> void:
	jump_held = false
	prev_hold_duration = hold_duration
	hold_duration = 0.0

func on_aim_area_touched(touch_pos):
	is_firing = true
	is_blocking = false

func on_aim_area_released():
	is_firing = false
	fire_modifier = player_stats.fire_rate * -0.5
	progressive_speed = 1.0
	
func on_block_area_touched(touch_pos):
	is_blocking = true
	parry_time = Time.get_ticks_msec() / 1000.0
	anim_player.play("Init_block")

func on_block_area_released():
	is_blocking = false
	anim_player.play("EndBlock")

func take_damage(amount: float):
	var did_damage = false
	var did_shield
	if is_blocking and parry_time + parry_window > Time.get_ticks_msec() / 1000.0:
		var nova_inst = nova.instantiate()
		get_tree().get_current_scene().add_child(nova_inst)
		nova_inst.global_position = global_position
		nova_inst.global_basis = global_basis
		nova_inst.scale = Vector3(1,1,1) * player_stats.nova_size
	if is_blocking and current_block > 0.0:
		current_block -= amount
	elif shield > 0:
		shield -= 1
		did_damage = false
		did_shield = true
	else:
		did_damage = true
		health -= amount
	if health <= 0.0:
		Engine.time_scale = 1.0
		get_tree().reload_current_scene()
		return
	bone_handler.shake_camera()
	if did_damage:
		var damage_slow = 0.8
		while damage_slow > 0.0:
			Engine.time_scale = 1.0 - damage_slow
			print (Engine.time_scale)
			damage_slow -= 0.03 * Engine.time_scale
			await get_tree().physics_frame
		Engine.time_scale = 1.0
	if did_shield:
		await restore_shield()
		
func restore_shield():
	await get_tree().create_timer(30.0).timeout
	if shield < player_stats.shield_max:
		shield += 1
func _on_animation_player_animation_finished(anim_name: StringName) -> void:
	if anim_name == "Fire":
		anim_player.play("Idle")
		bone_handler.anim_turn = true
	if anim_name == "Init_block":
		anim_player.play("Blocking")
	if anim_name == "EndBlock":
		anim_player.play("Idle")


func _on_animation_player_current_animation_changed(name: String) -> void:
	print("anim name: " + name)

func get_xp_for_level(level: int) -> float:
	var base = 20.0
	var growth = 15.0
	var exponent = 1.75
	return base + growth * pow(level - 1, exponent)

func award_xp(amount: int):
	xp_accumulated += amount
	print("Awarded ", amount, " XP. Total XP: ", xp_accumulated)
	
	var xp_for_next_level = get_xp_for_level(current_level + 1)
	while xp_accumulated >= xp_for_next_level:
		current_level += 1
		xp_accumulated = 0
		var upgrade = get_random_upgrade()
		for val in upgrade.values:
			if val.op == "add":
				player_stats[val.name] += val.value
			elif val.op == "mul":
				player_stats[val.name] *= val.value
				player_stats.fire_rate = max(0.1, player_stats.fire_rate)
			if val.name == "max_health":
				health += val.value
			if val.name == "shield_max":
				shield += val.value
			if val.name == "proj_speed":
				player_stats.proj_speed = max(player_stats.proj_speed, 4.0)
			player_stats[val.name]
		health = min(health + 1, player_stats.max_health)
		$CanvasLayer/UpgradesText.text = "Level Up! Current Level: " + str(current_level) + "\n"
		$CanvasLayer/UpgradesText.text += "Upgraded: " + upgrade.description
		await get_tree().create_timer(10.0).timeout
		$CanvasLayer/UpgradesText.text = ""
