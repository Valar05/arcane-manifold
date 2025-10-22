extends Node3D

@export var damage = 20
@onready var area = $Nova/Area3D
var hit_targets = []
var target_group = "enemies"

func _ready():
	$AnimationPlayer.play("nova")

func _process(delta: float) -> void:
	var hits = area.get_overlapping_bodies()
	
	for hit in hits:
		if hit not in hit_targets and hit.is_in_group(target_group):
			hit_targets.append(hit)
			hit.take_damage(damage, hit.global_position, global_position - hit.global_position)

func _on_animation_player_animation_finished(anim_name: StringName) -> void:
	queue_free()
