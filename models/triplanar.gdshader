shader_type spatial;
render_mode cull_back, depth_draw_opaque, specular_schlick_ggx;

uniform sampler2D albedo_tex : source_color;
uniform sampler2D normal_tex : hint_normal;
uniform sampler2D roughness_tex;

uniform float meters_per_repeat = 0.5;
uniform float sharpness  = 4.0;        // triplanar weight exponent
uniform float normal_strength = 1.0;   // 0..2 is reasonable
uniform float roughness_base = 0.65;
uniform float roughness_influence = 0.75;
uniform float specular_strength = 0.5;

// 0 = WORLD, 1 = ANCHORED_WORLD (no swim on translation), 2 = LOCAL
uniform int mapping_mode = 1;
uniform vec3 uv_offset = vec3(0.0);

// ---------------- varyings we need ----------------
varying vec3 v_world_pos;
varying vec3 v_world_nrm;   // geometric normal in world space
varying vec3 v_local_pos;
varying vec3 v_obj_origin_ws;

void vertex() {
    // world position & geometric world normal
    vec4 wp4 = MODEL_MATRIX * vec4(VERTEX, 1.0);
    v_world_pos = wp4.xyz;

    // correct normal to world: use the upper-left 3x3 of MODEL_MATRIX
    // (if you have non-uniform scale, replace with inverse-transpose normal matrix)
    v_world_nrm = normalize((mat3(MODEL_MATRIX) * NORMAL));

    v_local_pos = VERTEX;
    v_obj_origin_ws = (MODEL_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
}

// -------- helpers (same tiling you had) ----------
vec3 tri_w(vec3 n, float s){
    // weights by axis dominance; use abs so edges blend nicely
    vec3 an = pow(abs(n), vec3(s));
    return an / max(an.x + an.y + an.z, 1e-5);
}
vec2 uv_xy(vec3 p, float sc){ return p.xy * sc; }
vec2 uv_yz(vec3 p, float sc){ return p.zy * sc; }
vec2 uv_xz(vec3 p, float sc){ return p.xz * sc; }

// unpack DXT/PNG normal (in tangent space of the projection)
vec3 unpack_normal(vec3 ntex){
    vec3 n = ntex * 2.0 - 1.0;
    n.z = sqrt(max(1.0 - dot(n.xy, n.xy), 0.0));
    return normalize(n);
}

// basis to convert each projection’s tangent-space normal into WORLD space
const mat3 BASIS_XY = mat3( vec3(1.0,0.0,0.0),  // T=(+X)
                            vec3(0.0,1.0,0.0),  // B=(+Y)
                            vec3(0.0,0.0,1.0)); // N=(+Z)
const mat3 BASIS_YZ = mat3( vec3(0.0,0.0,1.0),  // T=(+Z)
                            vec3(0.0,1.0,0.0),  // B=(+Y)
                            vec3(1.0,0.0,0.0)); // N=(+X)
const mat3 BASIS_XZ = mat3( vec3(1.0,0.0,0.0),  // T=(+X)
                            vec3(0.0,0.0,1.0),  // B=(+Z)
                            vec3(0.0,1.0,0.0)); // N=(+Y)

void fragment() {
    float sc = 1.0 / max(meters_per_repeat, 1e-6);

    // choose the sampling space (this is only for UVs)
    vec3 sample_p;
    if (mapping_mode == 0) {
        sample_p = v_world_pos + uv_offset;
    } else if (mapping_mode == 1) {
        sample_p = (v_world_pos - v_obj_origin_ws) + uv_offset;
    } else {
        sample_p = v_local_pos + uv_offset;
    }

    // weights from the geometric WORLD normal (prevents “edge seams”)
    vec3 w = tri_w(v_world_nrm, sharpness);

    // ---------- Albedo (unchanged tiling) ----------
    vec3 c_xy = texture(albedo_tex, uv_xy(sample_p, sc)).rgb;
    vec3 c_yz = texture(albedo_tex, uv_yz(sample_p, sc)).rgb;
    vec3 c_xz = texture(albedo_tex, uv_xz(sample_p, sc)).rgb;
    ALBEDO = c_xy * w.z + c_yz * w.x + c_xz * w.y;

    // ---------- Roughness (unchanged tiling) ----------
    float r_xy = texture(roughness_tex, uv_xy(sample_p, sc)).r;
    float r_yz = texture(roughness_tex, uv_yz(sample_p, sc)).r;
    float r_xz = texture(roughness_tex, uv_xz(sample_p, sc)).r;
    float r_map = r_xy * w.z + r_yz * w.x + r_xz * w.y;
    ROUGHNESS = clamp(mix(roughness_base, r_map, clamp(roughness_influence, 0.0, 1.0)), 0.02, 0.98);
    SPECULAR  = specular_strength;

    // ---------- Triplanar NORMALS (space-correct) ----------
    // 1) Sample normal maps in each projection (tangent space of that projection)
    vec3 n_xy_ts = unpack_normal(texture(normal_tex, uv_xy(sample_p, sc)).rgb);
    vec3 n_yz_ts = unpack_normal(texture(normal_tex, uv_yz(sample_p, sc)).rgb);
    vec3 n_xz_ts = unpack_normal(texture(normal_tex, uv_xz(sample_p, sc)).rgb);

    // 2) Convert each to WORLD SPACE using its fixed basis
    vec3 n_xy_ws = normalize(BASIS_XY * n_xy_ts);
    vec3 n_yz_ws = normalize(BASIS_YZ * n_yz_ts);
    vec3 n_xz_ws = normalize(BASIS_XZ * n_xz_ts);

    // 3) Blend them by the same axis weights
    vec3 n_blend_ws = normalize(n_xy_ws * w.z + n_yz_ws * w.x + n_xz_ws * w.y);

    // 4) Perturb the geometric world normal by the blended detail
    //    Keep it subtle and project out any component that would flip it badly.
    vec3 g_ws = normalize(v_world_nrm);
    // make the detail purely tangential to the surface to avoid big flips
    vec3 detail_ws = normalize(n_blend_ws);
    detail_ws = normalize(detail_ws - g_ws * dot(detail_ws, g_ws));
    vec3 n_perturb_ws = normalize(g_ws + detail_ws * normal_strength);

    // 5) Godot expects VIEW-SPACE for the output NORMAL
    vec3 n_view = normalize(mat3(VIEW_MATRIX) * n_perturb_ws);
    NORMAL = n_view;
}
