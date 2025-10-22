extends WorldEnvironment
class_name VoxelWorld

# =================== World / chunk config ===================
@export var CHUNK_SIZE: int = 32
@export var VOXEL_SIZE: float = 3.0
@export var CHUNKS_X: int = 2
@export var CHUNKS_Y: int = 2
@export var CHUNKS_Z: int = 2
@export var WORLD_ORIGIN: Vector3 = Vector3.ZERO

@export var chunk_script: Script
@export var triplanar_material: Material

# =================== Island blobs (inverted cones) ==========
@export var keep_seed: bool = false
@export var seed: int = 1234
@export var target_room_count: int = 7
@export var min_center_separation_m: float = 36.0   # keep islands apart

# silhouette / window
@export var room_core_radius_m: float = 22.0        # base radius near the (noisy) top
@export var room_soft_m: float = 14.0               # radial feather (edge softness)
@export var cone_height_m: float = 40.0             # overall height
@export var cone_soft_m: float = 10.0               # vertical feather for top/bottom caps

# taper/flatness
@export var cone_taper: float = 0.55                # 0=cylinder, 1=strong taper (narrow bottom)
@export var top_flatness: float = 0.40              # rounds → flatter plateau shaping (pre-noise)

# top plateau NOISE (adds bump/terrace to top surface)
@export var top_noise_amp_m: float = 6.0            # vertical displacement amplitude of top
@export var top_noise_repeat_m: float = 48.0        # larger = broader bumps
@export var top_noise_power: float = 1.0            # >1 emphasizes peaks (1 = linear)
@export var top_edge_crumble: float = 0.12          # 0..~0.3 reduce radius near noisy crests

# fine silhouette noise
@export var room_noise_repeat_m: float = 36.0
@export var room_threshold: float = 0.52
@export var room_band: float = 0.06
@export var room_gamma: float = 1.1
@export var room_min_w: float = 0.40
@export var room_warp_amp_m: float = 2.0
@export var room_strength_m: float = 10.0           # subtract strength (solid mass)

# =================== Bridges (solid capsules) ===============
@export var extra_edges: int = 2
@export var bridge_radius_m: float = 5.5
@export var bridge_noise_amp: float = 0.20
@export var bridge_noise_repeat_m: float = 30.0
@export var bridge_strength_m: float = 8.0
@export var bridge_attach_up_m: float = 0.6 * 40.0  # relative to cone height (see _top_y)

@export var border_air_m: float = 2.0 * VOXEL_SIZE   # width of forced-air collar
@export var iso_bias: float = 0.0                    # small + pushes toward air (e.g., 0.1)
# =================== Small rocks (noise-carved) ===================
@export var small_noise_repeat_m: float = 18.0    # scale of blobs (smaller = larger blobs)
@export var small_noise_thresh: float = 0.72     # threshold to appear
@export var small_noise_band: float = 0.06       # soft edge width around threshold
@export var small_noise_gamma: float = 1.0       # shape the blob interior (>1 = fuller)
@export var small_noise_strength_m: float = 5.0  # how much mass subtracts (solid)

# Optional sparsifier so blobs don’t merge into fields
@export var small_sparse_repeat_m: float = 80  # large-scale gate; higher = sparser pattern
@export var small_sparse_thresh: float = 0.65    # raise to reduce count (e.g., 0.6–0.7)

# Top flattening (noisy cap), reusing top_noise but at its own scale/amp
@export var small_top_flat_amp_m: float = 4.0    # vertical wiggle of the cap (0 = no cap)
@export var small_top_flat_repeat_m: float = 36.0
@export var small_top_soft_m: float = 2.5        # softness of the cap edge
@export var small_top_base_y_offset_m: float = 0.0  # shift cap up/down from world mid
@export var small_top_squash: float = 0.6  # 0..1, how much to squash above the cap


# =================== Internal state =========================
var WORLD_X: int
var WORLD_Y: int
var WORLD_Z: int

var room_centers: PackedVector3Array = PackedVector3Array()
var edges: Array[Vector2i] = []
var small_rocks: Array = []  # each: {c:Vector3, r:Vector3, rot:Basis}

# noises
var cavern_noise: FastNoiseLite        # interior silhouette
var room_warp_noise: FastNoiseLite     # domain warp
var bridge_noise: FastNoiseLite        # bridge wobble
var top_noise: FastNoiseLite           # top cap displacement (2D XZ)

signal all_chunks_ready
var _pending_chunks: int = 0
@onready var _loading_label: RichTextLabel = get_node_or_null("CanvasLayer/LoadingLabel")

# ======================== Lifecycle =========================
func _ready() -> void:
	WORLD_X = CHUNKS_X * CHUNK_SIZE
	WORLD_Y = CHUNKS_Y * CHUNK_SIZE
	WORLD_Z = CHUNKS_Z * CHUNK_SIZE
	_setup_noises()
	_generate_rooms_and_graph()
	_build_world_async()

# ========================= Helpers ==========================
func _world_size_m() -> Vector3:
	return Vector3(WORLD_X, WORLD_Y, WORLD_Z) * VOXEL_SIZE

func _world_center() -> Vector3:
	var size_ws: Vector3 = _world_size_m()
	return WORLD_ORIGIN + size_ws * 0.5

static func _smoothstep(a: float, b: float, x: float) -> float:
	if a == b:
		return float(x >= b)
	var t: float = clampf((x - a) / (b - a), 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)
func _rand_unit(rng: RandomNumberGenerator) -> float:
	return rng.randf_range(-1.0, 1.0)

func _rand_dir(rng: RandomNumberGenerator) -> Vector3:
	var v := Vector3(_rand_unit(rng), _rand_unit(rng), _rand_unit(rng))
	return v.normalized() if v.length_squared() > 1e-6 else Vector3.UP

func _rand_basis(rng: RandomNumberGenerator) -> Basis:
	# random orientation (uniform-ish)
	var f := _rand_dir(rng)
	var r := _rand_dir(rng)
	var u := f.cross(r).normalized()
	if u.length_squared() < 1e-6:
		u = f.cross(Vector3(0,1,0)).normalized()
	var r2 := u.cross(f).normalized()
	return Basis(r2, u, f)  # columns


# Noisy top height at (x,z) for island centered at c
func _top_y(c: Vector3, x: float, z: float) -> float:
	var h: float = maxf(cone_height_m, 0.001)
	var base_top: float = c.y + 0.5 * h
	var rep: float = maxf(top_noise_repeat_m, 0.001)
	var n: float = top_noise.get_noise_2d((x - c.x)/rep, (z - c.z)/rep) * 0.5 + 0.5 # 0..1
	if top_noise_power > 0.0:
		n = pow(n, top_noise_power)
	return base_top + top_noise_amp_m * (n - 0.5) * 2.0 * 0.5  # center about base_top

# Bottom height (kept clean; make a little soft lip via cone_soft_m)
func _bot_y(c: Vector3) -> float:
	return c.y - 0.5 * cone_height_m

# Radial allowance for inverted cone (with minor crumble near noisy ridges)
func _cone_radial_allow(c: Vector3, y: float, x: float, z: float) -> float:
	var h: float = maxf(cone_height_m, 0.001)
	var s: float = clampf((y - (c.y - 0.5 * h)) / h, 0.0, 1.0) # 0 bottom .. 1 top
	var flat_pow: float = 1.0 + top_flatness * 2.0
	var s_flat: float = pow(s, flat_pow)
	var bottom_scale: float = maxf(1.0 - cone_taper, 0.1)
	var radial_scale: float = lerp(bottom_scale, 1.0, s_flat)
	var allow := room_core_radius_m * radial_scale

	# crumble: slightly shrink radius where top noise is cresting
	if top_edge_crumble > 0.0:
		var rep: float = maxf(top_noise_repeat_m, 0.001)
		var n: float = top_noise.get_noise_2d((x - c.x)/rep, (z - c.z)/rep) * 0.5 + 0.5
		var crest: float = abs(n - 0.5) * 2.0  # 0 in flats, 1 at extremes
		allow *= (1.0 - top_edge_crumble * crest)
	return allow

# Vertical window with *noisy* top cap and soft bottom cap; returns 0..1
func _vertical_window_noisy_top(c: Vector3, p: Vector3) -> float:
	var y_top := _top_y(c, p.x, p.z)
	var y_bot := _bot_y(c)

	# inside above bottom (feathered)
	var m_bottom := _smoothstep(y_bot - cone_soft_m, y_bot + cone_soft_m, p.y)

	# inside below (noisy) top (feathered)
	var m_top := 1.0 - _smoothstep(y_top - cone_soft_m, y_top + cone_soft_m, p.y)

	return clampf(m_bottom * m_top, 0.0, 1.0)

# ======================== Density ===========================
# Convention: ρ < 0 = SOLID, ρ > 0 = AIR
func get_density_ws(p: Vector3) -> float:
	# --- ISLANDS: inverted cone with NOISY TOP
	var cav_m: float = 0.0
	if room_centers.size() > 0 and room_strength_m > 0.0:
		var nearest_i: int = 0
		var best_d2: float = 1.0e30
		for i in range(room_centers.size()):
			var dd2 := p.distance_squared_to(room_centers[i])
			if dd2 < best_d2:
				best_d2 = dd2
				nearest_i = i
		var c := room_centers[nearest_i]

		var m_y: float = _vertical_window_noisy_top(c, p)
		if m_y > 0.0:
			var q: Vector3 = p - c

			# anisotropic radial mask with crumble
			var allow_r: float = maxf(_cone_radial_allow(c, p.y, p.x, p.z), 0.001)
			var r_xy: float = Vector2(q.x, q.z).length()
			var m_r: float = 1.0 - _smoothstep(allow_r - room_soft_m, allow_r + room_soft_m, r_xy)

			var m_win: float = m_y * m_r
			if m_win > 0.0:
				# optional domain warp
				if room_warp_amp_m > 0.0:
					var repw: float = maxf(room_noise_repeat_m, 0.001)
					var wx: float = room_warp_noise.get_noise_3d(q.x/repw, q.y/repw, q.z/repw)
					var wy: float = room_warp_noise.get_noise_3d((q.x+17.1)/repw, (q.y-9.3)/repw, (q.z+3.7)/repw)
					var wz: float = room_warp_noise.get_noise_3d((q.x-4.2)/repw, (q.y+5.9)/repw, (q.z-11.8)/repw)
					q += Vector3(wx, wy, wz) * room_warp_amp_m

				# band-pass silhouette
				var rep: float = maxf(room_noise_repeat_m, 0.001)
				var n01: float = cavern_noise.get_noise_3d(q.x/rep, q.y/rep, q.z/rep) * 0.5 + 0.5
				var w_raw: float = 1.0 - _smoothstep(room_threshold - room_band, room_threshold + room_band, n01)

				var w: float = 0.0
				if w_raw > room_min_w:
					w = (w_raw - room_min_w) / (1.0 - room_min_w)
					if room_gamma > 0.0:
						w = pow(w, room_gamma)

				cav_m = room_strength_m * w * m_win

	# --- BRIDGES: connect to *noisy top* heights
	var br_m: float = 0.0
	if edges.size() > 0 and bridge_radius_m > 0.0:
		var best_axis_w: float = 0.0
		for e in edges:
			var ca := room_centers[e.x]
			var cb := room_centers[e.y]
			var a_top := Vector3(ca.x, _top_y(ca, ca.x, ca.z) + bridge_attach_up_m / maxf(cone_height_m, 0.001), ca.z)
			var b_top := Vector3(cb.x, _top_y(cb, cb.x, cb.z) + bridge_attach_up_m / maxf(cone_height_m, 0.001), cb.z)

			var ab: Vector3 = b_top - a_top
			var ab_len2: float = ab.length_squared()
			var tseg: float = clampf((p - a_top).dot(ab) / ab_len2, 0.0, 1.0) if ab_len2 > 1e-6 else 0.0
			var closest: Vector3 = a_top + ab * tseg

			var wob01: float = bridge_noise.get_noise_3d(
				closest.x / maxf(bridge_noise_repeat_m, 0.001),
				closest.y / maxf(bridge_noise_repeat_m, 0.001),
				closest.z / maxf(bridge_noise_repeat_m, 0.001)
			) * 0.5 + 0.5
			var r_here: float = bridge_radius_m * (1.0 + bridge_noise_amp * (wob01 - 0.5))

			var sdf_m: float = r_here - p.distance_to(closest)
			var axis_w: float = clampf(sdf_m / maxf(r_here, 0.001), 0.0, 1.0)
			if axis_w > best_axis_w:
				best_axis_w = axis_w

		br_m = bridge_strength_m * best_axis_w
	# --- SMALL ROCKS: carve blobs directly from cavern_noise (soft threshold) ---
	var sr_m: float = 0.0
	if small_noise_strength_m > 0.0:
		# high‑freq noise for blob presence
		var rep_s := maxf(small_noise_repeat_m, 0.001)
		var n01 := cavern_noise.get_noise_3d(p.x/rep_s, p.y/rep_s, p.z/rep_s) * 0.5 + 0.5

		# soft threshold → 0..1 mask
		var w_raw := _smoothstep(small_noise_thresh - small_noise_band, small_noise_thresh + small_noise_band, n01)
		if small_noise_gamma > 0.0:
			w_raw = pow(w_raw, small_noise_gamma)

		# optional large‑scale sparsifier so blobs don’t merge
		if small_sparse_repeat_m > 0.0:
			var rep_gate := maxf(small_sparse_repeat_m, 0.001)
			var g01 := cavern_noise.get_noise_3d(p.x/rep_gate + 17.0, p.y/rep_gate - 29.0, p.z/rep_gate + 11.0) * 0.5 + 0.5
			var gate := _smoothstep(small_sparse_thresh - 0.02, small_sparse_thresh + 0.02, g01)
			w_raw *= gate

		# noisy top squash (asymmetric: only damp above, never zero)
		if small_top_flat_amp_m > 0.0 and small_top_soft_m > 0.0 and small_top_squash > 0.0:
			var y_cap := _small_top_y(p.x, p.z)
			var dy := maxf(0.0, p.y - y_cap)  # only above the cap
			# smooth falloff: 1 at cap, decreasing over ~small_top_soft_m..2*soft_m
			var squash := 1.0 - small_top_squash * _smoothstep(0.0, small_top_soft_m * 2.0, dy)
			w_raw *= clampf(squash, 0.0, 1.0)


		sr_m = small_noise_strength_m * w_raw


	# final: air baseline, subtract solid fields
		# final: air baseline, subtract solid fields
	var density: float = 1.0
	density -= cav_m
	density -= br_m
	density -= sr_m   # ← add small rocks

	# (keep your border-air + iso_bias)
	var m_border := _border_air_mask(p)
	density = lerp(1.0, density, m_border) + iso_bias
	return density
# Noisy top cap for small rocks at (x,z); centered around world mid + offset.

func _small_top_y(x: float, z: float) -> float:
	var C := _world_center()
	var rep := maxf(small_top_flat_repeat_m, 0.001)
	var n01 := top_noise.get_noise_2d(x/rep, z/rep) * 0.5 + 0.5
	return C.y + small_top_base_y_offset_m + (n01 - 0.5) * 2.0 * small_top_flat_amp_m

# ======================= Noise setup ========================
func _setup_noises() -> void:
	if !keep_seed:
		seed = randi()
	cavern_noise = FastNoiseLite.new()
	cavern_noise.seed = seed
	cavern_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	cavern_noise.frequency = 1.0
	cavern_noise.fractal_octaves = 1
	cavern_noise.fractal_gain = 0.5

	room_warp_noise = FastNoiseLite.new()
	room_warp_noise.seed = seed ^ 0x777777
	room_warp_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	room_warp_noise.frequency = 1.0
	room_warp_noise.fractal_octaves = 2
	room_warp_noise.fractal_gain = 0.5

	bridge_noise = FastNoiseLite.new()
	bridge_noise.seed = seed ^ 0x5A5A5A
	bridge_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	bridge_noise.frequency = 1.0
	bridge_noise.fractal_octaves = 2
	bridge_noise.fractal_gain = 0.5

	top_noise = FastNoiseLite.new()
	top_noise.seed = seed ^ 0x13579BDF
	top_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	top_noise.frequency = 1.0
	top_noise.fractal_octaves = 3
	top_noise.fractal_gain = 0.45

# ======================= Graph building =====================
func _generate_rooms_and_graph() -> void:
	room_centers = _pick_room_centers(target_room_count)
	edges = _mst_indices(room_centers)

	var rng := RandomNumberGenerator.new()
	rng.seed = seed ^ 0xA5A5
	var pairs: Array[Vector2i] = []
	var n := room_centers.size()
	for i in range(n):
		for j in range(i + 1, n):
			pairs.append(Vector2i(i, j))
	pairs.shuffle()
	for k in range(min(extra_edges, pairs.size())):
		edges.append(pairs[k])

func _pick_room_centers(nwant: int) -> PackedVector3Array:
	var C := _world_center()
	var size := _world_size_m()
	var half := size * 0.5

	var rng := RandomNumberGenerator.new()
	rng.seed = seed ^ 0xDEADBEEF

	var pts: Array[Vector3] = []
	var tries := 0
	var max_tries := 4000
	var min_sep2 := min_center_separation_m * min_center_separation_m
	var margin := maxf(room_core_radius_m * 0.5, 4.0)

	var lo := C - half + Vector3(margin, margin, margin)
	var hi := C + half - Vector3(margin, margin, margin)

	while pts.size() < nwant and tries < max_tries:
		tries += 1
		var p := Vector3(
			rng.randf_range(lo.x, hi.x),
			rng.randf_range(lo.y, hi.y),
			rng.randf_range(lo.z, hi.z)
		)
		var ok := true
		for q in pts:
			if p.distance_squared_to(q) < min_sep2:
				ok = false
				break
		if ok:
			pts.append(p)

	while pts.size() < nwant:
		var p2 := Vector3(
			rng.randf_range(lo.x, hi.x),
			rng.randf_range(lo.y, hi.y),
			rng.randf_range(lo.z, hi.z)
		)
		pts.append(p2)

	return PackedVector3Array(pts)

# 0..1 mask: 0 = at border (force air), 1 = interior (use density)
func _border_air_mask(p: Vector3) -> float:
	var minp := WORLD_ORIGIN
	var maxp := WORLD_ORIGIN + _world_size_m()
	var dx := minf(p.x - minp.x, maxp.x - p.x)
	var dy := minf(p.y - minp.y, maxp.y - p.y)
	var dz := minf(p.z - minp.z, maxp.z - p.z)
	var d  := minf(minf(dx, dy), dz)                      # distance to nearest face
	return _smoothstep(0.0, maxf(border_air_m, 0.001), d) # 0 near border → 1 inside


func _mst_indices(points: PackedVector3Array) -> Array[Vector2i]:
	var n: int = points.size()
	var result: Array[Vector2i] = []
	if n <= 1:
		return result
	var visited := PackedInt32Array()
	visited.resize(n)
	for i in range(n):
		visited[i] = 0
	visited[0] = 1
	var steps := 0
	while steps < n - 1:
		var best_i := -1
		var best_j := -1
		var best_d := 1.0e20
		for i in range(n):
			if visited[i] == 0:
				continue
			for j in range(n):
				if visited[j] == 1:
					continue
				var d := points[i].distance_to(points[j])
				if d < best_d:
					best_d = d; best_i = i; best_j = j
		if best_j == -1:
			break
		result.append(Vector2i(best_i, best_j))
		visited[best_j] = 1
		steps += 1
	return result

func _build_world_async() -> void:
	# Freeze gameplay time
	Engine.time_scale = 0.0
	if _loading_label:
		_loading_label.visible = true
	# let the UI render the label this frame
	await get_tree().process_frame

	# spawn & await all chunks finishing
	await _spawn_chunks_async()

	# Unfreeze + hide label
	if _loading_label:
		_loading_label.visible = false
	Engine.time_scale = 1.0
	
func _spawn_chunks_async() -> void:
	var chunk_extent: float = CHUNK_SIZE * VOXEL_SIZE
	_pending_chunks = 0

	for cz in range(CHUNKS_Z):
		for cy in range(CHUNKS_Y):
			for cx in range(CHUNKS_X):
				var chunk: Node3D = Node3D.new()
				if chunk_script:
					chunk.set_script(chunk_script)
				chunk.set("CHUNK_SIZE", CHUNK_SIZE)
				chunk.set("VOXEL_SIZE", VOXEL_SIZE)
				chunk.set("world_node", get_path())
				if triplanar_material:
					chunk.set("triplanar_material", triplanar_material)
				chunk.global_transform.origin = WORLD_ORIGIN + Vector3(cx, cy, cz) * chunk_extent
				add_child(chunk)

				# If the chunk script exposes a "chunk_ready" signal, await it
				if chunk.has_signal("chunk_ready"):
					_pending_chunks += 1
					# defer connect so we don't miss immediate emits
					chunk.connect("chunk_ready", Callable(self, "_on_chunk_ready"), CONNECT_DEFERRED)

	# If no chunks to wait on (e.g., synchronous build), we're done
	if _pending_chunks == 0:
		return

	# Wait until all chunks report ready
	await self.all_chunks_ready

func _on_chunk_ready() -> void:
	_pending_chunks -= 1
	if _pending_chunks <= 0:
		emit_signal("all_chunks_ready")
