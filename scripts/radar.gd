extends Control

@export var player_path: NodePath
@export var max_range: float = 90.0              # world meters shown by the sphere radius
@export var pitch_deg: float = 25.0              # the visual tilt of the sphere
@export var radius_px: float = 800.0             # pixel radius used for plotting icons
@export var group_name_enemies := "enemies"      # put all enemies in this group
@export var front_alpha: float = 0.8
@export var back_alpha: float = 1.0
@export var min_scale: float = 0.6               # far
@export var max_scale: float = 1.2               # near

# Optional: different icon scenes for front/back (or use the same)
@export var front_icon_scene: PackedScene
@export var back_icon_scene: PackedScene

var _player: Node3D
var _front_icons: Control

# pool: enemy -> {front: Control, back: Control}
var _icons := {}

func _ready() -> void:
	_player = get_node(player_path) as Node3D
	_front_icons = $FrontIcons
	# Make sure outline images are above/back:
	$BackSphere.z_index  = 0
	$FrontSphere.z_index = 2
	$FrontIcons.z_index  = 3

func _process(_dt: float) -> void:
	if _player == null: return

	# ensure icons for all current enemies
	_sync_icon_pool()

	# update every icon position/scale/visibility
	var enemies := get_tree().get_nodes_in_group(group_name_enemies)
	for e in enemies:
		if not e is Node3D: continue
		_update_enemy_icon(e)

	# cleanup removed enemies
	for e in _icons.keys():
		if not is_instance_valid(e) or not enemies.has(e):
			_destroy_icons_for_enemy(e)

# --- helpers ---

func _sync_icon_pool() -> void:
	for e in get_tree().get_nodes_in_group(group_name_enemies):
		if not e is Node3D: continue
		if not _icons.has(e):
			var front_icon := _make_icon(true)
			var back_icon  := _make_icon(false)
			_icons[e] = { "front": front_icon, "back": back_icon }

func _make_icon(is_front: bool) -> Control:
	var scene := front_icon_scene if is_front else back_icon_scene
	var icon: Control
	if scene:
		icon = scene.instantiate()
	else:
		# simple fallback: a small colored circle
		var c := ColorRect.new()
		c.color = Color(1, 0.15, 0.15, front_alpha) if is_front else Color(0.15, 1, 0.15, back_alpha)
		c.size = Vector2(14, 14)
		c.pivot_offset = c.size * 0.5
		c.corner_radius_top_left = 7
		c.corner_radius_top_right = 7
		c.corner_radius_bottom_left = 7
		c.corner_radius_bottom_right = 7
		icon = c
	icon.modulate.a = front_alpha if is_front  else back_alpha
	(_front_icons).add_child(icon)
	return icon

func _destroy_icons_for_enemy(e) -> void:
	var entry = _icons.get(e, null)
	if entry:
		for k in ["front", "back"]:
			var ic = entry[k]
			if is_instance_valid(ic):
				ic.queue_free()
		_icons.erase(e)
func _update_enemy_icon(e: Node3D) -> void:
	var rel: Vector3 = e.global_transform.origin - _player.global_transform.origin
	var dist := rel.length()
	if dist <= 0.001: dist = 0.001

	# clamp to range (keep direction for plotting)
	var clamped := rel.normalized() * max_range if dist > max_range else rel
	dist = clamped.length()

	# --- REPLACE your "local" calc with a yaw-only basis ---
	# Build a basis that only tracks the player's yaw (no pitch/roll)
	var f := -_player.global_transform.basis.z
	f.y = 0.0
	if f.length() < 0.0001:
		f = Vector3.FORWARD
	f = f.normalized()
	var r := Vector3.UP.cross(f).normalized()
	var u := Vector3.UP
	var yaw_basis := Basis(r, u, -f)  # columns X=right, Y=up, Z=forward

	var local := yaw_basis.inverse() * clamped
	# -------------------------------------------------------

	# Hemisphere from true player space (no visual pitch)
	var EPS := 0.0001
	var is_front := local.z > EPS
	var is_back  := local.z < -EPS

	# Rotate only for plotting (visual tilt)
	var pitch := deg_to_rad(pitch_deg)
	var v_plot := Basis(Vector3(1,0,0), pitch) * (local.normalized())

	# Optional: counter the visual foreshortening so vertical reads stronger
	var y_comp :float= -v_plot.y * (1.0 / max(0.0001, cos(pitch)))

	# 2D pos & scale
	var pos2 := Vector2(v_plot.x, y_comp) * _distance_to_radius(dist)
	pos2 = size * 0.5 + pos2

	var t: float = clamp(dist / max_range, 0.0, 1.0)
	var sc: float = lerp(max_scale, min_scale, t)

	var icons = _icons[e]
	var icon_f: Control = icons["front"]
	var icon_b: Control = icons["back"]

	if is_front or (!is_front and !is_back):
		icon_f.visible = true
		icon_b.visible = false
		icon_f.position = pos2
		icon_f.scale = Vector2(sc, sc)
	else:
		icon_f.visible = false
		icon_b.visible = true
		icon_b.position = pos2
		icon_b.scale = Vector2(sc, sc)


func _distance_to_radius(d: float) -> float:
	# linear mapping: 0..max_range -> 0..radius_px
	return radius_px * (d / max_range)
