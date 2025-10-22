extends Node3D

@export var tracks: Array[AudioStream]

# Global Audio Manager - handles time scale effects on all audio players
# This script should be added as an AutoLoad singleton

var current_time_scale: float = 1.0
var audio_players: Array[AudioStreamPlayer] = []
var audio_players_2d: Array[AudioStreamPlayer2D] = []
var audio_players_3d: Array[AudioStreamPlayer3D] = []

func _ready():
	# Monitor time scale changes
	set_process(true)
	print("Audio Manager initialized")

func _process(_delta):
	# Check if time scale has changed
	if not is_equal_approx(Engine.time_scale, current_time_scale):
		current_time_scale = Engine.time_scale
		_update_all_audio_time_scale()

func _update_all_audio_time_scale():
	print("Updating audio time scale to: ", current_time_scale)
	
	# Find all audio players in the scene tree
	_find_all_audio_players()
	
	# Update all audio players
	for player in audio_players:
		if is_instance_valid(player):
			player.pitch_scale = max(0.75, current_time_scale)
	
	for player in audio_players_2d:
		if is_instance_valid(player):
			player.pitch_scale = max(0.75, current_time_scale)
	
	for player in audio_players_3d:
		if is_instance_valid(player):
			player.pitch_scale = max(0.75, current_time_scale)

func _find_all_audio_players():
	# Clear arrays
	audio_players.clear()
	audio_players_2d.clear()
	audio_players_3d.clear()
	
	# Recursively find all audio players in the scene tree
	_find_audio_players_recursive(get_tree().root)

func _find_audio_players_recursive(node: Node):
	# Check if this node is an audio player
	if node is AudioStreamPlayer and node.bus == "Sfx":
		audio_players.append(node as AudioStreamPlayer)
	elif node is AudioStreamPlayer2D and node.bus == "Sfx" :
		audio_players_2d.append(node as AudioStreamPlayer2D)
	elif node is AudioStreamPlayer3D and node.bus == "Sfx":
		audio_players_3d.append(node as AudioStreamPlayer3D)
	
	# Recursively check all children
	for child in node.get_children():
		_find_audio_players_recursive(child)

# Optional: Force update all audio players (can be called manually)
func force_update_audio():
	_update_all_audio_time_scale()

# Optional: Set custom time scale for audio (independent of Engine.time_scale)
func set_audio_time_scale(scale: float):
	current_time_scale = scale
	_update_all_audio_time_scale()
