extends AudioStreamPlayer2D

# MusicPlayer: Plays all tracks in exported array randomly, no repeats until all played, persists across scene reloads.
var unplayed_tracks: Array[AudioStream] = []
var tracks: Array[AudioStream] = []
var current_track: AudioStream = null
var player: AudioStreamPlayer2D = null

func _ready():
	connect("finished", Callable(self, "_on_track_finished"))
	var track_holder = get_tree().current_scene.find_child("TrackHolder")
	tracks = track_holder.tracks if track_holder else []
	
func _process(_delta):
	if player and player.playing:
		return
	player = AudioStreamPlayer2D.new()
	add_child(player)
	_play_next()

func _play_next():
	player.bus = "Music"
	if unplayed_tracks.is_empty():
		var track_holder = get_tree().current_scene.find_child("TrackHolder")
		tracks = track_holder.tracks if track_holder else []
		unplayed_tracks = tracks.duplicate()
	var idx = randi() % unplayed_tracks.size()
	player.stream = unplayed_tracks[idx]
	unplayed_tracks.remove_at(idx)
	player.play()

func _on_track_finished():
	_play_next()
