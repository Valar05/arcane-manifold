extends Node3D
class_name VoxelChunk

@export var CHUNK_SIZE:int = 32
@export var VOXEL_SIZE:float = 4.0
@export var world_node:NodePath
@export var triplanar_material:Material
@export var snap_to_grid_on_ready:bool = true
@export var build_collision:bool = true
@export var collision_every_n_builds:int = 1
@export var iso_level:float = 0.0
@export var normal_from_density:bool = true
@export var DEBUG_DISABLE_CULL:bool = false

const ISO_EPS:float = 1e-6
const GRAD_STEP_MULT:float = 1.5

@onready var mesh_instance := MeshInstance3D.new()
@onready var body := StaticBody3D.new()
@onready var col_shape := CollisionShape3D.new()

var world
var chunk_voxel_origin:Vector3i

# threading state
var _thread:Thread
var _cancel:bool = false
var _building:bool = false
var _request_version:int = 0
var _applied_version:int = -1
var _build_count:int = 0
@export var debug_show_normals: bool = false
@export var flip_normals_for_test: bool = false
signal chunk_ready 
var _dbg_norm_mat: ShaderMaterial


func _ready() -> void:
	world =(get_parent()) if world_node.is_empty() else (get_node(world_node))
	assert(world and world.has_method("get_density_ws"), "VoxelWorld must implement get_density_ws(p:Vector3)->float")

	# snap this node to chunk grid, compute integer chunk voxel origin
	var rel:Vector3 = (global_transform.origin - world.WORLD_ORIGIN) / VOXEL_SIZE
	var snapped_rel:Vector3i = Vector3i(
		int(floor(rel.x / CHUNK_SIZE)) * CHUNK_SIZE,
		int(floor(rel.y / CHUNK_SIZE)) * CHUNK_SIZE,
		int(floor(rel.z / CHUNK_SIZE)) * CHUNK_SIZE
	)
	chunk_voxel_origin = snapped_rel
	if snap_to_grid_on_ready:
		global_transform.origin = world.WORLD_ORIGIN + Vector3(chunk_voxel_origin) * VOXEL_SIZE

	add_child(mesh_instance)
	add_child(body)
	body.add_child(col_shape)

	if triplanar_material and DEBUG_DISABLE_CULL and triplanar_material is BaseMaterial3D:
		(triplanar_material as BaseMaterial3D).cull_mode = BaseMaterial3D.CULL_DISABLED

	rebuild_mesh_async()

func _exit_tree() -> void:
	_cancel = true
	if _thread and _thread.is_started():
		_thread.wait_to_finish()

# ---------- public API ----------
func mark_dirty() -> void:
	rebuild_mesh_async()

func _process(_delta):
	if not _building:
		emit_signal("chunk_ready")
		set_process(false)

func rebuild_mesh_async() -> void:
	_request_version += 1
	if _building:
		_cancel = true
		return
	_start_thread(_request_version)

func _start_thread(version:int) -> void:
	_cancel = false
	_building = true
	_thread = Thread.new()
	_thread.start(Callable(self, "_thread_build").bind(version))

func _thread_build(version:int) -> void:
	var arrays:Array = _build_mc_arrays()
	if _cancel:
		_building = false
		return
	call_deferred("_apply_arrays", arrays, version)

func _apply_arrays(arrays:Array, version:int) -> void:
	if version < _applied_version:
		_building = false
		return
	_applied_version = version

	var verts:PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var norms:PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var inds:PackedInt32Array    = arrays[Mesh.ARRAY_INDEX]

	if verts.is_empty() or inds.is_empty() or norms.size() != verts.size():
		mesh_instance.mesh = null
		_building = false
		if _cancel:
			_cancel = false
			_start_thread(_request_version)
		return

	# Optional: flip normals to sanity-check shading
	if flip_normals_for_test:
		var nfix := PackedVector3Array()
		nfix.resize(norms.size())
		for i in norms.size():
			nfix[i] = -norms[i]
		arrays[Mesh.ARRAY_NORMAL] = nfix

	var arr_mesh := ArrayMesh.new()
	arr_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)

	mesh_instance.mesh = arr_mesh
	# Assign your real material or the debug override
	if debug_show_normals:
		mesh_instance.material_override = _get_debug_norm_material()
	else:
		mesh_instance.material_override = null  # clear override
		if triplanar_material:
			arr_mesh.surface_set_material(0, triplanar_material)
			# after you assign the ShaderMaterial to the ArrayMesh surface:
			var sh := mesh_instance.mesh.surface_get_material(0) as ShaderMaterial
			if sh:
				sh.set_shader_parameter("anchor_ws", world.WORLD_ORIGIN)



	if build_collision:
		_build_count += 1
		if _build_count % collision_every_n_builds == 0 and arr_mesh.get_surface_count() > 0:
			col_shape.shape = arr_mesh.create_trimesh_shape()

	_building = false
	if _cancel:
		_cancel = false
		_start_thread(_request_version)
	if _applied_version == _request_version:
		emit_signal("chunk_ready")

# ===============================
# Marching Cubes (epsilon + safe grad)
# ===============================
static func _didx(x:int, y:int, z:int, S:int) -> int:
	return x + y * S + z * S * S

func _build_mc_arrays() -> Array:
	var N:int = CHUNK_SIZE
	var S:int = N + 1
	var base_ws:Vector3 = world.WORLD_ORIGIN + Vector3(chunk_voxel_origin) * VOXEL_SIZE

	# sample densities on (N+1)^3 shared grid
	var dens := PackedFloat32Array()
	dens.resize(S * S * S)

	for z:int in range(S):
		var wz:float = base_ws.z + z * VOXEL_SIZE
		for y:int in range(S):
			var wy:float = base_ws.y + y * VOXEL_SIZE
			for x:int in range(S):
				var wx:float = base_ws.x + x * VOXEL_SIZE
				dens[_didx(x,y,z,S)] = world.get_density_ws(Vector3(wx,wy,wz))
		if _cancel: return _mk_arrays(PackedVector3Array(), PackedVector3Array(), PackedInt32Array())

	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var indices := PackedInt32Array()

	var edge_vert:Array = []
	edge_vert.resize(12)

	for z:int in range(N):
		for y:int in range(N):
			for x:int in range(N):
				# gather corner densities
				var i000:int = _didx(x,  y,  z,  S)
				var i100:int = _didx(x+1,y,  z,  S)
				var i110:int = _didx(x+1,y+1,z,  S)
				var i010:int = _didx(x,  y+1,z,  S)
				var i001:int = _didx(x,  y,  z+1, S)
				var i101:int = _didx(x+1,y,  z+1, S)
				var i111:int = _didx(x+1,y+1,z+1, S)
				var i011:int = _didx(x,  y+1,z+1, S)

				var c := [
					dens[i000], dens[i100], dens[i110], dens[i010],
					dens[i001], dens[i101], dens[i111], dens[i011]
				]

				# cube index with epsilon
				var ci:int = 0
				if c[0] < iso_level - ISO_EPS: ci |= 1
				if c[1] < iso_level - ISO_EPS: ci |= 2
				if c[2] < iso_level - ISO_EPS: ci |= 4
				if c[3] < iso_level - ISO_EPS: ci |= 8
				if c[4] < iso_level - ISO_EPS: ci |= 16
				if c[5] < iso_level - ISO_EPS: ci |= 32
				if c[6] < iso_level - ISO_EPS: ci |= 64
				if c[7] < iso_level - ISO_EPS: ci |= 128

				if EDGE_TABLE[ci] == 0: continue

				var p000:Vector3 = Vector3(x,  y,  z)   * VOXEL_SIZE
				var p100:Vector3 = Vector3(x+1,y,  z)   * VOXEL_SIZE
				var p110:Vector3 = Vector3(x+1,y+1,z)   * VOXEL_SIZE
				var p010:Vector3 = Vector3(x,  y+1,z)   * VOXEL_SIZE
				var p001:Vector3 = Vector3(x,  y,  z+1) * VOXEL_SIZE
				var p101:Vector3 = Vector3(x+1,y,  z+1) * VOXEL_SIZE
				var p111:Vector3 = Vector3(x+1,y+1,z+1) * VOXEL_SIZE
				var p011:Vector3 = Vector3(x,  y+1,z+1) * VOXEL_SIZE

				if (EDGE_TABLE[ci] & 1)   != 0: edge_vert[0]  = _lerp_local(p000,p100, c[0],c[1])
				if (EDGE_TABLE[ci] & 2)   != 0: edge_vert[1]  = _lerp_local(p100,p110, c[1],c[2])
				if (EDGE_TABLE[ci] & 4)   != 0: edge_vert[2]  = _lerp_local(p110,p010, c[2],c[3])
				if (EDGE_TABLE[ci] & 8)   != 0: edge_vert[3]  = _lerp_local(p010,p000, c[3],c[0])
				if (EDGE_TABLE[ci] & 16)  != 0: edge_vert[4]  = _lerp_local(p001,p101, c[4],c[5])
				if (EDGE_TABLE[ci] & 32)  != 0: edge_vert[5]  = _lerp_local(p101,p111, c[5],c[6])
				if (EDGE_TABLE[ci] & 64)  != 0: edge_vert[6]  = _lerp_local(p111,p011, c[6],c[7])
				if (EDGE_TABLE[ci] & 128) != 0: edge_vert[7]  = _lerp_local(p011,p001, c[7],c[4])
				if (EDGE_TABLE[ci] & 256) != 0: edge_vert[8]  = _lerp_local(p000,p001, c[0],c[4])
				if (EDGE_TABLE[ci] & 512) != 0: edge_vert[9]  = _lerp_local(p100,p101, c[1],c[5])
				if (EDGE_TABLE[ci] & 1024)!= 0: edge_vert[10] = _lerp_local(p110,p111, c[2],c[6])
				if (EDGE_TABLE[ci] & 2048)!= 0: edge_vert[11] = _lerp_local(p010,p011, c[3],c[7])

				var t:int = 0
				while t < 16 and TRI_TABLE[ci * 16 + t] != -1:
					var a:int = TRI_TABLE[ci * 16 + t]; t += 1
					var b:int = TRI_TABLE[ci * 16 + t]; t += 1
					var d:int = TRI_TABLE[ci * 16 + t]; t += 1
					if a < 0 or b < 0 or d < 0: break

					var va:Vector3 = edge_vert[a]
					var vb:Vector3 = edge_vert[b]
					var vd:Vector3 = edge_vert[d]

					var base:int = verts.size()
					verts.push_back(va); verts.push_back(vb); verts.push_back(vd)

					if normal_from_density:
						var na:Vector3 = _grad_ws(va + base_ws)
						var nb:Vector3 = _grad_ws(vb + base_ws)
						var nd:Vector3 = _grad_ws(vd + base_ws)

						# Transform world normals into local space of this chunk
						var xform: Transform3D = global_transform.affine_inverse()
						na = (xform.basis * na).normalized()
						nb = (xform.basis * nb).normalized()
						nd = (xform.basis * nd).normalized()

						norms.push_back(na); norms.push_back(nb); norms.push_back(nd)
					else:
						var ntri:Vector3 = ((vb - va).cross(vd - va)).normalized()
						norms.push_back(ntri); norms.push_back(ntri); norms.push_back(ntri)

					indices.push_back(base + 0)
					indices.push_back(base + 1)
					indices.push_back(base + 2)

	return _mk_arrays(verts, norms, indices)

# ---------- helpers ----------
func _lerp_local(aL:Vector3, bL:Vector3, va:float, vb:float) -> Vector3:
	if abs(iso_level - va) < ISO_EPS: return aL
	if abs(iso_level - vb) < ISO_EPS: return bL
	if abs(va - vb) < 1e-12: return (aL + bL) * 0.5
	var t:float = (iso_level - va) / (vb - va)  # do NOT clamp
	return aL.lerp(bL, t)

func _grad_ws(p_ws: Vector3) -> Vector3:
	var e: float = VOXEL_SIZE * GRAD_STEP_MULT * 0.5
	var dx: float = world.get_density_ws(p_ws + Vector3(e,0,0)) - world.get_density_ws(p_ws - Vector3(e,0,0))
	var dy: float = world.get_density_ws(p_ws + Vector3(0,e,0)) - world.get_density_ws(p_ws - Vector3(0,e,0))
	var dz: float = world.get_density_ws(p_ws + Vector3(0,0,e)) - world.get_density_ws(p_ws - Vector3(0,0,e))
	var g: Vector3 = Vector3(dx,dy,dz)
	# If the gradient is tiny (flat/ambiguous), fall back to sphere-ish normal from center to point.
	if g.length_squared() < 1e-8:
		var C: Vector3 = world.WORLD_ORIGIN + (Vector3(chunk_voxel_origin) + Vector3(0.5,0.5,0.5) * CHUNK_SIZE) * VOXEL_SIZE
		g = (p_ws - C)
	return g.normalized()

func _mk_arrays(verts:PackedVector3Array, norms:PackedVector3Array, indices:PackedInt32Array) -> Array:
	var arrays:Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_INDEX]  = indices
	return arrays

func _get_debug_norm_material() -> ShaderMaterial:
	if _dbg_norm_mat:
		return _dbg_norm_mat
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_opaque;

// If you want to see WORLD-space normals instead of view-space, set USE_WORLD to 1
const bool USE_WORLD = false;

void fragment() {
	// Godot provides NORMAL in VIEW space in fragment stage.
	vec3 n = normalize(NORMAL);
	if (USE_WORLD) {
		// Convert to world: N_world = (inverse(VIEW_MATRIX) * N_view)
		n = normalize((inverse(VIEW_MATRIX) * vec4(n, 0.0)).xyz);
	}
	// Visualize as RGB in [0,1]
	ALBEDO = n * 0.5 + 0.5;
}
"""
	_dbg_norm_mat = ShaderMaterial.new()
	_dbg_norm_mat.shader = sh
	return _dbg_norm_mat


# --- Marching Cubes tables (standard) ---
var EDGE_TABLE:PackedInt32Array = PackedInt32Array([
	0x0,0x109,0x203,0x30a,0x406,0x50f,0x605,0x70c,
	0x80c,0x905,0xa0f,0xb06,0xc0a,0xd03,0xe09,0xf00,
	0x190,0x99,0x393,0x29a,0x596,0x49f,0x795,0x69c,
	0x99c,0x895,0xb9f,0xa96,0xd9a,0xc93,0xf99,0xe90,
	0x230,0x339,0x33,0x13a,0x636,0x73f,0x435,0x53c,
	0xa3c,0xb35,0x83f,0x936,0xe3a,0xf33,0xc39,0xd30,
	0x3a0,0x2a9,0x1a3,0xaa,0x7a6,0x6af,0x5a5,0x4ac,
	0xbac,0xaa5,0x9af,0x8a6,0xfaa,0xea3,0xda9,0xca0,
	0x460,0x569,0x663,0x76a,0x66,0x16f,0x265,0x36c,
	0xc6c,0xd65,0xe6f,0xf66,0x86a,0x963,0xa69,0xb60,
	0x5f0,0x4f9,0x7f3,0x6fa,0x1f6,0xff,0x3f5,0x2fc,
	0xdfc,0xcf5,0xfff,0xef6,0x9fa,0x8f3,0xbf9,0xaf0,
	0x650,0x759,0x453,0x55a,0x256,0x35f,0x55,0x15c,
	0xe5c,0xf55,0xc5f,0xd56,0xa5a,0xb53,0x859,0x950,
	0x7c0,0x6c9,0x5c3,0x4ca,0x3c6,0x2cf,0x1c5,0xcc,
	0xfcc,0xec5,0xdcf,0xcc6,0xbca,0xac3,0x9c9,0x8c0,
	0x8c0,0x9c9,0xac3,0xbca,0xcc6,0xdcf,0xec5,0xfcc,
	0xcc,0x1c5,0x2cf,0x3c6,0x4ca,0x5c3,0x6c9,0x7c0,
	0x950,0x859,0xb53,0xa5a,0xd56,0xc5f,0xf55,0xe5c,
	0x15c,0x55,0x35f,0x256,0x55a,0x453,0x759,0x650,
	0xaf0,0xbf9,0x8f3,0x9fa,0xef6,0xfff,0xcf5,0xdfc,
	0x2fc,0x3f5,0xff,0x1f6,0x6fa,0x7f3,0x4f9,0x5f0,
	0xb60,0xa69,0x963,0x86a,0xf66,0xe6f,0xd65,0xc6c,
	0x36c,0x265,0x16f,0x66,0x76a,0x663,0x569,0x460,
	0xca0,0xda9,0xea3,0xfaa,0x8a6,0x9af,0xaa5,0xbac,
	0x4ac,0x5a5,0x6af,0x7a6,0xaa,0x1a3,0x2a9,0x3a0,
	0xd30,0xc39,0xf33,0xe3a,0x936,0x83f,0xb35,0xa3c,
	0x53c,0x435,0x73f,0x636,0x13a,0x33,0x339,0x230,
	0xe90,0xf99,0xc93,0xd9a,0xa96,0xb9f,0x895,0x99c,
	0x69c,0x795,0x49f,0x596,0x29a,0x393,0x99,0x190,
	0xf00,0xe09,0xd03,0xc0a,0xb06,0xa0f,0x905,0x80c,
	0x70c,0x605,0x50f,0x406,0x30a,0x203,0x109,0x0
])

# tri table flattened (256 * 16). (Same as the standard table you pasted before.)
var TRI_TABLE:PackedInt32Array = PackedInt32Array([
	-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 1, 9, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 8, 3, 9, 8, 1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 3, 1, 2, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	9, 2, 10, 0, 2, 9, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	2, 8, 3, 2, 10, 8, 10, 9, 8, -1, -1, -1, -1, -1, -1, -1,
	3, 11, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 11, 2, 8, 11, 0, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 9, 0, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 11, 2, 1, 9, 11, 9, 8, 11, -1, -1, -1, -1, -1, -1, -1,
	3, 10, 1, 11, 10, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 10, 1, 0, 8, 10, 8, 11, 10, -1, -1, -1, -1, -1, -1, -1,
	3, 9, 0, 3, 11, 9, 11, 10, 9, -1, -1, -1, -1, -1, -1, -1,
	9, 8, 10, 10, 8, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 7, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 3, 0, 7, 3, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 1, 9, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 1, 9, 4, 7, 1, 7, 3, 1, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 10, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	3, 4, 7, 3, 0, 4, 1, 2, 10, -1, -1, -1, -1, -1, -1, -1,
	9, 2, 10, 9, 0, 2, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1,
	2, 10, 9, 2, 9, 7, 2, 7, 3, 7, 9, 4, -1, -1, -1, -1,
	8, 4, 7, 3, 11, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	11, 4, 7, 11, 2, 4, 2, 0, 4, -1, -1, -1, -1, -1, -1, -1,
	9, 0, 1, 8, 4, 7, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1,
	4, 7, 11, 9, 4, 11, 9, 11, 2, 9, 2, 1, -1, -1, -1, -1,
	3, 10, 1, 3, 11, 10, 7, 8, 4, -1, -1, -1, -1, -1, -1, -1,
	1, 11, 10, 1, 4, 11, 1, 0, 4, 7, 11, 4, -1, -1, -1, -1,
	4, 7, 8, 9, 0, 11, 9, 11, 10, 11, 0, 3, -1, -1, -1, -1,
	4, 7, 11, 4, 11, 9, 9, 11, 10, -1, -1, -1, -1, -1, -1, -1,
	9, 5, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	9, 5, 4, 0, 8, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 5, 4, 1, 5, 0, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	8, 5, 4, 8, 3, 5, 3, 1, 5, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 10, 9, 5, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	3, 0, 8, 1, 2, 10, 4, 9, 5, -1, -1, -1, -1, -1, -1, -1,
	5, 2, 10, 5, 4, 2, 4, 0, 2, -1, -1, -1, -1, -1, -1, -1,
	2, 10, 5, 3, 2, 5, 3, 5, 4, 3, 4, 8, -1, -1, -1, -1,
	9, 5, 4, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 11, 2, 0, 8, 11, 4, 9, 5, -1, -1, -1, -1, -1, -1, -1,
	0, 5, 4, 0, 1, 5, 2, 3, 11, -1, -1, -1, -1, -1, -1, -1,
	2, 1, 5, 2, 5, 8, 2, 8, 11, 4, 8, 5, -1, -1, -1, -1,
	10, 3, 11, 10, 1, 3, 9, 5, 4, -1, -1, -1, -1, -1, -1, -1,
	4, 9, 5, 0, 8, 1, 8, 10, 1, 8, 11, 10, -1, -1, -1, -1,
	5, 4, 0, 5, 0, 11, 5, 11, 10, 11, 0, 3, -1, -1, -1, -1,
	5, 4, 8, 5, 8, 10, 10, 8, 11, -1, -1, -1, -1, -1, -1, -1,
	9, 7, 8, 5, 7, 9, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	9, 3, 0, 9, 5, 3, 5, 7, 3, -1, -1, -1, -1, -1, -1, -1,
	0, 7, 8, 0, 1, 7, 1, 5, 7, -1, -1, -1, -1, -1, -1, -1,
	1, 5, 3, 3, 5, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	9, 7, 8, 9, 5, 7, 10, 1, 2, -1, -1, -1, -1, -1, -1, -1,
	10, 1, 2, 9, 5, 0, 5, 3, 0, 5, 7, 3, -1, -1, -1, -1,
	8, 0, 2, 8, 2, 5, 8, 5, 7, 10, 5, 2, -1, -1, -1, -1,
	2, 10, 5, 2, 5, 3, 3, 5, 7, -1, -1, -1, -1, -1, -1, -1,
	7, 9, 5, 7, 8, 9, 3, 11, 2, -1, -1, -1, -1, -1, -1, -1,
	9, 5, 7, 9, 7, 2, 9, 2, 0, 2, 7, 11, -1, -1, -1, -1,
	2, 3, 11, 0, 1, 8, 1, 7, 8, 1, 5, 7, -1, -1, -1, -1,
	11, 2, 1, 11, 1, 7, 7, 1, 5, -1, -1, -1, -1, -1, -1, -1,
	9, 5, 8, 8, 5, 7, 10, 1, 3, 10, 3, 11, -1, -1, -1, -1,
	5, 7, 0, 5, 0, 9, 7, 11, 0, 1, 0, 10, 11, 10, 0, -1,
	11, 10, 0, 11, 0, 3, 10, 5, 0, 8, 0, 7, 5, 7, 0, -1,
	11, 10, 5, 7, 11, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	10, 6, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 3, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	9, 0, 1, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 8, 3, 1, 9, 8, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1,
	1, 6, 5, 2, 6, 1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 6, 5, 1, 2, 6, 3, 0, 8, -1, -1, -1, -1, -1, -1, -1,
	9, 6, 5, 9, 0, 6, 0, 2, 6, -1, -1, -1, -1, -1, -1, -1,
	5, 9, 8, 5, 8, 2, 5, 2, 6, 3, 2, 8, -1, -1, -1, -1,
	2, 3, 11, 10, 6, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	11, 0, 8, 11, 2, 0, 10, 6, 5, -1, -1, -1, -1, -1, -1, -1,
	0, 1, 9, 2, 3, 11, 5, 10, 6, -1, -1, -1, -1, -1, -1, -1,
	5, 10, 6, 1, 9, 2, 9, 11, 2, 9, 8, 11, -1, -1, -1, -1,
	6, 3, 11, 6, 5, 3, 5, 1, 3, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 11, 0, 11, 5, 0, 5, 1, 5, 11, 6, -1, -1, -1, -1,
	3, 11, 6, 0, 3, 6, 0, 6, 5, 0, 5, 9, -1, -1, -1, -1,
	6, 5, 9, 6, 9, 11, 11, 9, 8, -1, -1, -1, -1, -1, -1, -1,
	5, 10, 6, 4, 7, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 3, 0, 4, 7, 3, 6, 5, 10, -1, -1, -1, -1, -1, -1, -1,
	1, 9, 0, 5, 10, 6, 8, 4, 7, -1, -1, -1, -1, -1, -1, -1,
	10, 6, 5, 1, 9, 7, 1, 7, 3, 7, 9, 4, -1, -1, -1, -1,
	6, 1, 2, 6, 5, 1, 4, 7, 8, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 5, 5, 2, 6, 3, 0, 4, 3, 4, 7, -1, -1, -1, -1,
	8, 4, 7, 9, 0, 5, 0, 6, 5, 0, 2, 6, -1, -1, -1, -1,
	7, 3, 9, 7, 9, 4, 3, 2, 9, 5, 9, 6, 2, 6, 9, -1,
	3, 11, 2, 7, 8, 4, 10, 6, 5, -1, -1, -1, -1, -1, -1, -1,
	5, 10, 6, 4, 7, 2, 4, 2, 0, 2, 7, 11, -1, -1, -1, -1,
	0, 1, 9, 4, 7, 8, 2, 3, 11, 5, 10, 6, -1, -1, -1, -1,
	9, 2, 1, 9, 11, 2, 9, 4, 11, 7, 11, 4, 5, 10, 6, -1,
	8, 4, 7, 3, 11, 5, 3, 5, 1, 5, 11, 6, -1, -1, -1, -1,
	5, 1, 11, 5, 11, 6, 1, 0, 11, 7, 11, 4, 0, 4, 11, -1,
	0, 5, 9, 0, 6, 5, 0, 3, 6, 11, 6, 3, 8, 4, 7, -1,
	6, 5, 9, 6, 9, 11, 4, 7, 9, 7, 11, 9, -1, -1, -1, -1,
	10, 4, 9, 6, 4, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 10, 6, 4, 9, 10, 0, 8, 3, -1, -1, -1, -1, -1, -1, -1,
	10, 0, 1, 10, 6, 0, 6, 4, 0, -1, -1, -1, -1, -1, -1, -1,
	8, 3, 1, 8, 1, 6, 8, 6, 4, 6, 1, 10, -1, -1, -1, -1,
	1, 4, 9, 1, 2, 4, 2, 6, 4, -1, -1, -1, -1, -1, -1, -1,
	3, 0, 8, 1, 2, 9, 2, 4, 9, 2, 6, 4, -1, -1, -1, -1,
	0, 2, 4, 4, 2, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	8, 3, 2, 8, 2, 4, 4, 2, 6, -1, -1, -1, -1, -1, -1, -1,
	10, 4, 9, 10, 6, 4, 11, 2, 3, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 2, 2, 8, 11, 4, 9, 10, 4, 10, 6, -1, -1, -1, -1,
	3, 11, 2, 0, 1, 6, 0, 6, 4, 6, 1, 10, -1, -1, -1, -1,
	6, 4, 1, 6, 1, 10, 4, 8, 1, 2, 1, 11, 8, 11, 1, -1,
	9, 6, 4, 9, 3, 6, 9, 1, 3, 11, 6, 3, -1, -1, -1, -1,
	8, 11, 1, 8, 1, 0, 11, 6, 1, 9, 1, 4, 6, 4, 1, -1,
	3, 11, 6, 3, 6, 0, 0, 6, 4, -1, -1, -1, -1, -1, -1, -1,
	6, 4, 8, 11, 6, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	7, 10, 6, 7, 8, 10, 8, 9, 10, -1, -1, -1, -1, -1, -1, -1,
	0, 7, 3, 0, 10, 7, 0, 9, 10, 6, 7, 10, -1, -1, -1, -1,
	10, 6, 7, 1, 10, 7, 1, 7, 8, 1, 8, 0, -1, -1, -1, -1,
	10, 6, 7, 10, 7, 1, 1, 7, 3, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 6, 1, 6, 8, 1, 8, 9, 8, 6, 7, -1, -1, -1, -1,
	2, 6, 9, 2, 9, 1, 6, 7, 9, 0, 9, 3, 7, 3, 9, -1,
	7, 8, 0, 7, 0, 6, 6, 0, 2, -1, -1, -1, -1, -1, -1, -1,
	7, 3, 2, 6, 7, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	2, 3, 11, 10, 6, 8, 10, 8, 9, 8, 6, 7, -1, -1, -1, -1,
	2, 0, 7, 2, 7, 11, 0, 9, 7, 6, 7, 10, 9, 10, 7, -1,
	1, 8, 0, 1, 7, 8, 1, 10, 7, 6, 7, 10, 2, 3, 11, -1,
	11, 2, 1, 11, 1, 7, 10, 6, 1, 6, 7, 1, -1, -1, -1, -1,
	8, 9, 6, 8, 6, 7, 9, 1, 6, 11, 6, 3, 1, 3, 6, -1,
	0, 9, 1, 11, 6, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	7, 8, 0, 7, 0, 6, 3, 11, 0, 11, 6, 0, -1, -1, -1, -1,
	7, 11, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	7, 6, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	3, 0, 8, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 1, 9, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	8, 1, 9, 8, 3, 1, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1,
	10, 1, 2, 6, 11, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 10, 3, 0, 8, 6, 11, 7, -1, -1, -1, -1, -1, -1, -1,
	2, 9, 0, 2, 10, 9, 6, 11, 7, -1, -1, -1, -1, -1, -1, -1,
	6, 11, 7, 2, 10, 3, 10, 8, 3, 10, 9, 8, -1, -1, -1, -1,
	7, 2, 3, 6, 2, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	7, 0, 8, 7, 6, 0, 6, 2, 0, -1, -1, -1, -1, -1, -1, -1,
	2, 7, 6, 2, 3, 7, 0, 1, 9, -1, -1, -1, -1, -1, -1, -1,
	1, 6, 2, 1, 8, 6, 1, 9, 8, 8, 7, 6, -1, -1, -1, -1,
	10, 7, 6, 10, 1, 7, 1, 3, 7, -1, -1, -1, -1, -1, -1, -1,
	10, 7, 6, 1, 7, 10, 1, 8, 7, 1, 0, 8, -1, -1, -1, -1,
	0, 3, 7, 0, 7, 10, 0, 10, 9, 6, 10, 7, -1, -1, -1, -1,
	7, 6, 10, 7, 10, 8, 8, 10, 9, -1, -1, -1, -1, -1, -1, -1,
	6, 8, 4, 11, 8, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	3, 6, 11, 3, 0, 6, 0, 4, 6, -1, -1, -1, -1, -1, -1, -1,
	8, 6, 11, 8, 4, 6, 9, 0, 1, -1, -1, -1, -1, -1, -1, -1,
	9, 4, 6, 9, 6, 3, 9, 3, 1, 11, 3, 6, -1, -1, -1, -1,
	6, 8, 4, 6, 11, 8, 2, 10, 1, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 10, 3, 0, 11, 0, 6, 11, 0, 4, 6, -1, -1, -1, -1,
	4, 11, 8, 4, 6, 11, 0, 2, 9, 2, 10, 9, -1, -1, -1, -1,
	10, 9, 3, 10, 3, 2, 9, 4, 3, 11, 3, 6, 4, 6, 3, -1,
	8, 2, 3, 8, 4, 2, 4, 6, 2, -1, -1, -1, -1, -1, -1, -1,
	0, 4, 2, 4, 6, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 9, 0, 2, 3, 4, 2, 4, 6, 4, 3, 8, -1, -1, -1, -1,
	1, 9, 4, 1, 4, 2, 2, 4, 6, -1, -1, -1, -1, -1, -1, -1,
	8, 1, 3, 8, 6, 1, 8, 4, 6, 6, 10, 1, -1, -1, -1, -1,
	10, 1, 0, 10, 0, 6, 6, 0, 4, -1, -1, -1, -1, -1, -1, -1,
	4, 6, 3, 4, 3, 8, 6, 10, 3, 0, 3, 9, 10, 9, 3, -1,
	10, 9, 4, 6, 10, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 9, 5, 7, 6, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 3, 4, 9, 5, 11, 7, 6, -1, -1, -1, -1, -1, -1, -1,
	5, 0, 1, 5, 4, 0, 7, 6, 11, -1, -1, -1, -1, -1, -1, -1,
	11, 7, 6, 8, 3, 4, 3, 5, 4, 3, 1, 5, -1, -1, -1, -1,
	9, 5, 4, 10, 1, 2, 7, 6, 11, -1, -1, -1, -1, -1, -1, -1,
	6, 11, 7, 1, 2, 10, 0, 8, 3, 4, 9, 5, -1, -1, -1, -1,
	7, 6, 11, 5, 4, 10, 4, 2, 10, 4, 0, 2, -1, -1, -1, -1,
	3, 4, 8, 3, 5, 4, 3, 2, 5, 10, 5, 2, 11, 7, 6, -1,
	7, 2, 3, 7, 6, 2, 5, 4, 9, -1, -1, -1, -1, -1, -1, -1,
	9, 5, 4, 0, 8, 6, 0, 6, 2, 6, 8, 7, -1, -1, -1, -1,
	3, 6, 2, 3, 7, 6, 1, 5, 0, 5, 4, 0, -1, -1, -1, -1,
	6, 2, 8, 6, 8, 7, 2, 1, 8, 4, 8, 5, 1, 5, 8, -1,
	9, 5, 4, 10, 1, 6, 1, 7, 6, 1, 3, 7, -1, -1, -1, -1,
	1, 6, 10, 1, 7, 6, 1, 0, 7, 8, 7, 0, 9, 5, 4, -1,
	4, 0, 10, 4, 10, 5, 0, 3, 10, 6, 10, 7, 3, 7, 10, -1,
	7, 6, 10, 7, 10, 8, 5, 4, 10, 4, 8, 10, -1, -1, -1, -1,
	6, 9, 5, 6, 11, 9, 11, 8, 9, -1, -1, -1, -1, -1, -1, -1,
	3, 6, 11, 0, 6, 3, 0, 5, 6, 0, 9, 5, -1, -1, -1, -1,
	0, 11, 8, 0, 5, 11, 0, 1, 5, 5, 6, 11, -1, -1, -1, -1,
	6, 11, 3, 6, 3, 5, 5, 3, 1, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 10, 9, 5, 11, 9, 11, 8, 11, 5, 6, -1, -1, -1, -1,
	0, 11, 3, 0, 6, 11, 0, 9, 6, 5, 6, 9, 1, 2, 10, -1,
	11, 8, 5, 11, 5, 6, 8, 0, 5, 10, 5, 2, 0, 2, 5, -1,
	6, 11, 3, 6, 3, 5, 2, 10, 3, 10, 5, 3, -1, -1, -1, -1,
	5, 8, 9, 5, 2, 8, 5, 6, 2, 3, 8, 2, -1, -1, -1, -1,
	9, 5, 6, 9, 6, 0, 0, 6, 2, -1, -1, -1, -1, -1, -1, -1,
	1, 5, 8, 1, 8, 0, 5, 6, 8, 3, 8, 2, 6, 2, 8, -1,
	1, 5, 6, 2, 1, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 3, 6, 1, 6, 10, 3, 8, 6, 5, 6, 9, 8, 9, 6, -1,
	10, 1, 0, 10, 0, 6, 9, 5, 0, 5, 6, 0, -1, -1, -1, -1,
	0, 3, 8, 5, 6, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	10, 5, 6, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	11, 5, 10, 7, 5, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	11, 5, 10, 11, 7, 5, 8, 3, 0, -1, -1, -1, -1, -1, -1, -1,
	5, 11, 7, 5, 10, 11, 1, 9, 0, -1, -1, -1, -1, -1, -1, -1,
	10, 7, 5, 10, 11, 7, 9, 8, 1, 8, 3, 1, -1, -1, -1, -1,
	11, 1, 2, 11, 7, 1, 7, 5, 1, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 3, 1, 2, 7, 1, 7, 5, 7, 2, 11, -1, -1, -1, -1,
	9, 7, 5, 9, 2, 7, 9, 0, 2, 2, 11, 7, -1, -1, -1, -1,
	7, 5, 2, 7, 2, 11, 5, 9, 2, 3, 2, 8, 9, 8, 2, -1,
	2, 5, 10, 2, 3, 5, 3, 7, 5, -1, -1, -1, -1, -1, -1, -1,
	8, 2, 0, 8, 5, 2, 8, 7, 5, 10, 2, 5, -1, -1, -1, -1,
	9, 0, 1, 5, 10, 3, 5, 3, 7, 3, 10, 2, -1, -1, -1, -1,
	9, 8, 2, 9, 2, 1, 8, 7, 2, 10, 2, 5, 7, 5, 2, -1,
	1, 3, 5, 3, 7, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 7, 0, 7, 1, 1, 7, 5, -1, -1, -1, -1, -1, -1, -1,
	9, 0, 3, 9, 3, 5, 5, 3, 7, -1, -1, -1, -1, -1, -1, -1,
	9, 8, 7, 5, 9, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	5, 8, 4, 5, 10, 8, 10, 11, 8, -1, -1, -1, -1, -1, -1, -1,
	5, 0, 4, 5, 11, 0, 5, 10, 11, 11, 3, 0, -1, -1, -1, -1,
	0, 1, 9, 8, 4, 10, 8, 10, 11, 10, 4, 5, -1, -1, -1, -1,
	10, 11, 4, 10, 4, 5, 11, 3, 4, 9, 4, 1, 3, 1, 4, -1,
	2, 5, 1, 2, 8, 5, 2, 11, 8, 4, 5, 8, -1, -1, -1, -1,
	0, 4, 11, 0, 11, 3, 4, 5, 11, 2, 11, 1, 5, 1, 11, -1,
	0, 2, 5, 0, 5, 9, 2, 11, 5, 4, 5, 8, 11, 8, 5, -1,
	9, 4, 5, 2, 11, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	2, 5, 10, 3, 5, 2, 3, 4, 5, 3, 8, 4, -1, -1, -1, -1,
	5, 10, 2, 5, 2, 4, 4, 2, 0, -1, -1, -1, -1, -1, -1, -1,
	3, 10, 2, 3, 5, 10, 3, 8, 5, 4, 5, 8, 0, 1, 9, -1,
	5, 10, 2, 5, 2, 4, 1, 9, 2, 9, 4, 2, -1, -1, -1, -1,
	8, 4, 5, 8, 5, 3, 3, 5, 1, -1, -1, -1, -1, -1, -1, -1,
	0, 4, 5, 1, 0, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	8, 4, 5, 8, 5, 3, 9, 0, 5, 0, 3, 5, -1, -1, -1, -1,
	9, 4, 5, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 11, 7, 4, 9, 11, 9, 10, 11, -1, -1, -1, -1, -1, -1, -1,
	0, 8, 3, 4, 9, 7, 9, 11, 7, 9, 10, 11, -1, -1, -1, -1,
	1, 10, 11, 1, 11, 4, 1, 4, 0, 7, 4, 11, -1, -1, -1, -1,
	3, 1, 4, 3, 4, 8, 1, 10, 4, 7, 4, 11, 10, 11, 4, -1,
	4, 11, 7, 9, 11, 4, 9, 2, 11, 9, 1, 2, -1, -1, -1, -1,
	9, 7, 4, 9, 11, 7, 9, 1, 11, 2, 11, 1, 0, 8, 3, -1,
	11, 7, 4, 11, 4, 2, 2, 4, 0, -1, -1, -1, -1, -1, -1, -1,
	11, 7, 4, 11, 4, 2, 8, 3, 4, 3, 2, 4, -1, -1, -1, -1,
	2, 9, 10, 2, 7, 9, 2, 3, 7, 7, 4, 9, -1, -1, -1, -1,
	9, 10, 7, 9, 7, 4, 10, 2, 7, 8, 7, 0, 2, 0, 7, -1,
	3, 7, 10, 3, 10, 2, 7, 4, 10, 1, 10, 0, 4, 0, 10, -1,
	1, 10, 2, 8, 7, 4, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 9, 1, 4, 1, 7, 7, 1, 3, -1, -1, -1, -1, -1, -1, -1,
	4, 9, 1, 4, 1, 7, 0, 8, 1, 8, 7, 1, -1, -1, -1, -1,
	4, 0, 3, 7, 4, 3, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	4, 8, 7, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	9, 10, 8, 10, 11, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	3, 0, 9, 3, 9, 11, 11, 9, 10, -1, -1, -1, -1, -1, -1, -1,
	0, 1, 10, 0, 10, 8, 8, 10, 11, -1, -1, -1, -1, -1, -1, -1,
	3, 1, 10, 11, 3, 10, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 2, 11, 1, 11, 9, 9, 11, 8, -1, -1, -1, -1, -1, -1, -1,
	3, 0, 9, 3, 9, 11, 1, 2, 9, 2, 11, 9, -1, -1, -1, -1,
	0, 2, 11, 8, 0, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	3, 2, 11, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	2, 3, 8, 2, 8, 10, 10, 8, 9, -1, -1, -1, -1, -1, -1, -1,
	9, 10, 2, 0, 9, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	2, 3, 8, 2, 8, 10, 0, 1, 8, 1, 10, 8, -1, -1, -1, -1,
	1, 10, 2, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	1, 3, 8, 9, 1, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 9, 1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	0, 3, 8, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1,
	-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1
])
