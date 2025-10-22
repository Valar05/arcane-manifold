extends Node3D

var xp = 20
var player
var gravity = 9.81
# Called every frame. 'delta' is the elapsed time since the previous frame.
func _process(delta: float) -> void:
	if global_position.y > 0.5:
		global_position.y -= gravity * delta
		if global_position.y < 0.5:
			global_position.y = 0.5
	var to_player = player.global_position - global_position
	if to_player.length() < player.player_stats.suction_radius:
		global_position = lerp(global_position, player.global_position, delta * 2)
	if to_player.length() < 0.1:
		player.award_xp(xp)
		queue_free()
