extends Node3D

signal return_to_pool(projectile_node: Node)

var speed: float = 10.0
var damage: float = 5.0
var lifetime: float = 10.0
var explosion_radius: float = 1.0
var is_impacting: bool = false
var target_group: String = "enemies"
var explosion_damage: float = 0.0
var shooter: Node3D = null

@export var camera_path: NodePath
@export var max_target_distance: float = 50.0
@export var angle_weight: float = 1.0       # angle matters most
@export var distance_weight: float = 0.15   # small influence vs angle
@export var angle_power: float = 1.5        # >1 tightens “center” preference
@export var stickiness_bonus: float = 0.15  # bias to keep current lock
@export var close_override_dist: float = 4.0
@export var close_override_bonus: float = 0.5
@onready var _cam: Camera3D

@onready var audio_player: AudioStreamPlayer3D = $AudioStreamPlayer3D
@onready var anim_player: AnimationPlayer = $AnimationPlayer
var hit_targets: Array = []
@onready var explosion_area = $Impact/Area3D

@export var max_turn_rate_deg: float = 720.0
@export var homing_strength: float = .1	  # 0..1
@export var target_homing_length = 10.0
var prev_homing_strength: float = 0.1
var is_returning_to_player = false
var was_returning_to_player = false
var _desired_dir_smooth: Vector3 = Vector3.ZERO
var target: Vector3 = Vector3.ZERO
var aim_target: Node3D
var has_target: bool = false
var is_orbiting: bool = false
var orbit_obj = null
var orbit_point = Vector3.ZERO

# true => global_position -= movement  (subtract to move forward)
const USE_SUBTRACT_MOVE: bool = false

func _ready() -> void:
	prev_homing_strength = homing_strength
	# set_as_top_level(true)  # uncomment if parent transforms are funky
	pass

func _travel_forward() -> Vector3:
	# Subtract mode => forward is +Z; Add mode => forward is -Z.
	return global_basis.z if USE_SUBTRACT_MOVE else -global_basis.z

func shoot() -> void:
	anim_player.play("RESET")

func _physics_process(delta: float) -> void:
	if !visible:
		return
	if is_returning_to_player and not is_orbiting and not is_impacting:
		has_target = true
		homing_strength = 1000.0
		was_returning_to_player = true
		if (shooter.global_position - global_position).length() <= shooter.orbit_radius - speed * delta:
			# is_orbiting = true
			# orbit_obj = shooter.find_child("Orbit")
			# get_parent().remove_child(self)
			# orbit_obj.add_child(self)
			# # Face right with global up
			# transform.basis = transform.basis.rotated(Vector3.UP, deg_to_rad(90.0))
			
			# speed = 0.0
			if explosion_damage < damage:
				explosion_damage = damage
			_start_impact_animation()
	else:
		if was_returning_to_player and not is_orbiting:
			# Just stopped returning; clear target to reacquire
			target = Vector3.ZERO
			has_target = false
			was_returning_to_player = false
			homing_strength = prev_homing_strength
	# Explosion phase (AoE tick)
	if is_impacting:
		if  explosion_damage > 0.0:
			var hits: Array = explosion_area.get_overlapping_bodies()
			for h in hits:
				if h not in hit_targets and h.is_in_group(target_group):
					hit_targets.append(h)
					_deal_damage(h, explosion_damage)
		return

	# Acquire/validate target
	# if !has_target:
	# 	target = _find_nearest_target()
	if (shooter.global_position + Vector3.UP * 1.5 - global_position ).length() > target_homing_length and aim_target == null:
		aim_target = _find_nearest_target()
	# Steering (bounded quaternion turn)
	if target and homing_strength > 0.0 and not is_orbiting:
		var homing_target = aim_target.global_position if aim_target != null and not is_returning_to_player else target
		var desired: Vector3 = (homing_target - global_position)
		if desired.length_squared() > 1e-12:
			desired = desired.normalized()
			_rotate_toward(desired, delta)

	# Compute exact step this frame
	var forward_direction: Vector3 = _travel_forward()
	var movement: Vector3 = -forward_direction * speed * delta
	var from: Vector3 = global_position
	var to: Vector3 = (global_position - movement) if USE_SUBTRACT_MOVE else (global_position + movement)

	# Raycast exactly along motion segment (x3 probes)
	var hit1 = raycast_segment(from, to)
	var hit2 = raycast_segment(from + Vector3.UP * 0.25, to + Vector3.UP * 0.25)
	var hit3 = raycast_segment(from - Vector3.UP * 0.5, to - Vector3.UP * 0.5)

	if hit1 or hit2 or hit3:
		
		if !did_hit(hit1):
			if !did_hit(hit2):
				did_hit(hit3)
	else:
		# Advance
		if not is_orbiting:
			global_position = to

		# Lifetime
		lifetime -= delta
		if lifetime <= 0.0:
			is_orbiting = false
			return_to_pool.emit(self)

func did_hit(hit):
	if hit.has("collider"):
		if is_orbiting:
			var scene = get_tree().get_current_scene()
			get_parent().remove_child(self)
			scene.add_child(self)
		_start_impact_animation()
		var col = hit.collider
		#if shooter.has("player_stats") and shooter.player_stats.spawn_projectile > 0.0:
			#var chance_to_spawn = randf() - shooter.player_stats.spawn_projectile
			#if chance_to_spawn >= 0.0:
				#shooter.
		if col and col.is_in_group(target_group):
			_deal_damage(col, damage)
			return true
	return false

func _rotate_toward(desired_dir: Vector3, delta: float) -> void:
	# Use the same forward convention as movement
	var f: Vector3 = -_travel_forward()
	if f.length_squared() < 1e-12:
		return
	f = f.normalized()

	if desired_dir.length_squared() < 1e-12:
		return
	desired_dir = desired_dir.normalized()

	var dot: float = clamp(f.dot(desired_dir), -1.0, 1.0)
	if dot > 0.9995:
		return

	var axis: Vector3 = f.cross(desired_dir)
	if axis.length_squared() < 1e-12:
		axis = f.cross(Vector3.UP)
		if axis.length_squared() < 1e-12:
			axis = f.cross(Vector3.FORWARD)
	axis = axis.normalized()

	var angle: float = acos(dot)
	var max_step: float = deg_to_rad(max_turn_rate_deg) * homing_strength * delta
	var step: float = min(angle, max_step)

	var q: Quaternion = Quaternion(axis, step)
	global_transform.basis = Basis(q) * global_transform.basis
	global_transform.basis = global_transform.basis.orthonormalized()

func raycast_segment(from: Vector3, to: Vector3) -> Dictionary:
	var space_state := get_world_3d().direct_space_state
	var query := PhysicsRayQueryParameters3D.create(from, to)
	query.exclude = [self, shooter, explosion_area]
	query.collide_with_bodies = true
	#query.collide_with_areas = true        # in case enemies are Area3D
	query.hit_from_inside = true           # helps with very short segments / starts inside
	return space_state.intersect_ray(query)

func _start_impact_animation() -> void:
	is_impacting = true
	is_orbiting = false
	audio_player.pitch_scale = (1.0 + sin(Time.get_ticks_msec() / 1000.0 * 5.0) * 0.1) * Engine.time_scale
	audio_player.play()
	anim_player.play("impact")
	scale *= explosion_radius
	$Impact/Area3D.monitorable = true
	$Impact/Area3D.monitoring = true

func reset_projectile() -> void:
	is_impacting = false
	if get_parent().name == "Orbit":
		var scene = get_tree().get_current_scene()
		get_parent().remove_child(self)
		scene.add_child(self)
	is_orbiting = false
	is_returning_to_player = false
	lifetime = 10.0
	aim_target = null
	_desired_dir_smooth = Vector3.ZERO
	if anim_player:
		anim_player.stop()

func _on_animation_player_animation_finished(anim_name: StringName) -> void:
	if anim_name == "impact":
		return_to_pool.emit(self)

func _deal_damage(target: Object, amount: float) -> void:
	if target.has_method("take_damage"):
		target.take_damage(amount, global_position, global_basis.z)

func _find_nearest_target() -> Node3D:
	var nodes: Array = get_tree().get_nodes_in_group(target_group)
	var best: Node3D = null
	var best_score: float = INF

	# Use projectile's own forward direction for targeting preference.

	for n in nodes:
		if !(n is Node3D) or !is_instance_valid(n):
			continue

		var to_target: Vector3 = n.global_position - global_position
		var dist: float = to_target.length()
		if dist < 0.001 or dist > max_target_distance:
			continue

		var dir: Vector3 = to_target / dist

		# Skip things behind the projectile (negative dot).
		var d: float = _travel_forward().normalized().dot(dir)  # [-1, 1]
		if d <= 0.0:  # behind projectile
			continue

		# Angle cost: 0 at dead-center (d=1), grows as you move off-center.
		# Using (1 - d) avoids acos; raise to power to sharpen center bias.
		var angle_cost: float = pow(1.0 - clamp(d, 0.0, 1.0), angle_power)

		# Distance cost: 0 when on top of us, 1 at max distance
		var dist_cost: float = clamp(dist / max_target_distance, 0.0, 1.0)

		# Weighted score (lower is better). Angle dominates.
		var score: float = angle_weight * angle_cost + distance_weight * dist_cost

		# Sticky lock: slightly favor the current target to avoid flicker
		if n == aim_target:
			score -= stickiness_bonus

		# Very close override: let near targets win even if slightly off-center
		if dist <= close_override_dist:
			score -= close_override_bonus

		if score < best_score:
			best_score = score
			best = n

	return best

	
