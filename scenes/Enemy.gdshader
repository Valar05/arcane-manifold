shader_type spatial;
render_mode cull_back, depth_draw_opaque, blend_mix;

// --- Textures ---
uniform sampler2D albedo_tex   : source_color; // sRGB albedo
uniform sampler2D roughness_tex;               // R channel = roughness (linear)
uniform sampler2D metallic_tex;                // R channel = metallic (linear)
uniform sampler2D normal_tex   : hint_normal;  // tangent-space normal map (linear)
uniform vec3 emission_color: source_color;
uniform float emission_strength = 0.0;

// --- Dissolution uniforms ---
uniform float progress : hint_range(0.0, 1.0) = 0.0;
uniform float voronoi_scale = 10.0;
uniform float edge_width = 0.1;
uniform vec3 glow_color: source_color = vec3(1.0, 0.3, 0.0);
uniform float glow_intensity = 2.0;

// --- UV controls ---
uniform vec2 uv_scale  = vec2(1.0, 1.0);
uniform vec2 uv_offset = vec2(0.0, 0.0);

// --- Albedo ---
uniform vec3  albedo_tint = vec3(1.0);
uniform float albedo_mul  = 1.0;

// --- Roughness / Metallic ---
uniform float roughness_mul = 1.0; // multiply roughness texture
uniform float metallic_mul  = 1.0; // multiply metallic texture

// --- Normal map ---
uniform float normal_strength = 1.0; // 0..2 typically

// Voronoi noise function - returns cell pattern with sharp boundaries
vec2 voronoi(vec2 pos) {
    vec2 i = floor(pos);
    vec2 f = fract(pos);
    
    float min_dist = 8.0;
    float second_min_dist = 8.0;
    vec2 closest_point = vec2(0.0);
    
    for(int y = -1; y <= 1; y++) {
        for(int x = -1; x <= 1; x++) {
            vec2 neighbor = vec2(float(x), float(y));
            vec2 point = neighbor + fract(sin(dot(i + neighbor, vec2(127.1, 311.7))) * vec2(43758.5453, 28001.8384));
            float dist = length(f - point);
            
            if(dist < min_dist) {
                second_min_dist = min_dist;
                min_dist = dist;
                closest_point = point;
            } else if(dist < second_min_dist) {
                second_min_dist = dist;
            }
        }
    }
    
    // Return the difference between first and second closest points
    // This creates the classic Voronoi cell boundaries
    return vec2(min_dist, second_min_dist - min_dist);
}

// Triplanar Voronoi sampling - uses cell boundaries for sharp edges
float sample_voronoi_triplanar(vec3 world_pos, vec3 world_normal) {
    vec3 abs_normal = abs(world_normal);
    abs_normal = pow(abs_normal, vec3(4.0)); // Sharpen blend
    abs_normal /= abs_normal.x + abs_normal.y + abs_normal.z;
    
    // Sample Voronoi on each plane and use the cell boundary value (.y)
    float voronoi_x = voronoi(world_pos.yz * voronoi_scale).y;
    float voronoi_y = voronoi(world_pos.xz * voronoi_scale).y;
    float voronoi_z = voronoi(world_pos.xy * voronoi_scale).y;
    
    return voronoi_x * abs_normal.x + voronoi_y * abs_normal.y + voronoi_z * abs_normal.z;
}

void fragment() {
    // Get Voronoi noise for dissolution pattern
    float voronoi_value = sample_voronoi_triplanar(VERTEX, NORMAL);
    
    // Dissolution test - discard pixels based on Voronoi and progress
    if (voronoi_value < progress) {
        discard;
    }
    
    // UVs
    vec2 uv = UV * uv_scale + uv_offset;

    // Albedo (sRGB texture is handled by :source_color import flag)
    vec3 albedo_texel = texture(albedo_tex, uv).rgb;
    vec3 albedo = albedo_texel * albedo_tint * albedo_mul;

    // Roughness & Metallic from R channel
    float rough_texel = texture(roughness_tex, uv).r;
    float metal_texel = texture(metallic_tex,  uv).r;

    float roughness = clamp(rough_texel * roughness_mul, 0.0, 1.0);
    float metallic  = clamp(metal_texel  * metallic_mul,  0.0, 1.0);

    // Normal map (tangent space) → world/view via TBN
    vec3 n_tan = texture(normal_tex, uv).rgb * 2.0 - 1.0;
    n_tan.xy *= normal_strength;
    n_tan = normalize(n_tan);

// Build TBN from built-ins
    mat3 TBN = mat3(TANGENT, BINORMAL, NORMAL);
    vec3 n_world = normalize(TBN * n_tan);

    // Calculate glow effect near dissolution edges
    float edge_distance = voronoi_value - progress;
    float edge_glow = 0.0;
    if (edge_distance > 0.0 && edge_distance < edge_width && progress > 0.0) {
        edge_glow = (edge_width - edge_distance) / edge_width;
        edge_glow = pow(edge_glow, 2.0) * glow_intensity;
    }

    // Output to Godot's PBR pipeline
    ALBEDO    = albedo;
    ROUGHNESS = roughness;
    METALLIC  = metallic;
    NORMAL    = n_world;
	EMISSION = (emission_color * emission_strength * albedo) + (glow_color * edge_glow);
    // Optional: tweak if you want a bit more fresnel/spec response
    // SPECULAR = 0.5; // default is 0.5
}
