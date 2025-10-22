shader_type spatial;
render_mode blend_add, unshaded, cull_disabled, depth_draw_never;

uniform sampler2D slash_tex : source_color;         // white-on-black slash mask
uniform sampler2D normal_map : hint_normal;         // tiling normal
uniform sampler2D screen_tex : hint_screen_texture; // screen color

// Movement
uniform float phase = 0.0;      // 0..1
uniform float motion_span = 1.0;
uniform float direction = 1.0;

// UV controls
uniform vec2 uv_scale  = vec2(1.0, 1.0);
uniform vec2 uv_offset = vec2(0.0, 0.5);

// Visual
uniform vec3  tint      = vec3(1.0, 0.4, 0.2);
uniform float strength  = 1.0;  // emissive intensity

// Fade (threshold) — higher = less visible
uniform float fade      = 0.0;  // 0..1

// Refraction
uniform float refract_strength = 0.015;
uniform float normal_tiling    = 6.0;
uniform float refract_mix      = 1.0;  // how much refracted replaces base inside mask

// Colorization controls
uniform float tint_mul  = 1.0;  // multiply-tint amount (0..1)
uniform float tint_fill = 0.0;  // lerp toward flat tint (0..1)

// ---- Chromatic aberration (applies ONLY to refracted sample) ----
// Option A (default): UV-based, no built-ins required
uniform float aberration_uv  = 0.0015; // ~UV units; try 0.001..0.004
// Option B (optional): pixel-accurate if you pass viewport_size from script
uniform vec2  viewport_size  = vec2(0.0); // set from script; leave 0,0 to ignore
uniform float aberration_px  = 1.5;       // pixels
uniform float aberration_mix = 1.0;       // 0..1 blend amount

// Debug
uniform bool show_uv   = false;
uniform bool show_mask = false;

uniform float alpha = 1.0;

vec3 sample_screen(vec2 uv) {
    return texture(screen_tex, clamp(uv, vec2(0.0), vec2(1.0))).rgb;
}

void fragment() {
    // UV & movement
    vec2 uv = UV * uv_scale + uv_offset;
    vec2 uv_shifted = uv - vec2(direction * phase * motion_span, 0.0);

    // Mask from slash texture (no CA ever applied here)
    vec3 rgb = texture(slash_tex, uv_shifted).rgb;
    float mask_raw = max(rgb.r, max(rgb.g, rgb.b));
    float f = clamp(fade, 0.0, 0.9999);
    float mask = clamp((mask_raw - f) / (1.0 - f), 0.0, 1.0);

    // Refraction normal (from normal map)
    vec2 n_uv = uv_shifted * normal_tiling;
    vec3 nrm = texture(normal_map, n_uv).rgb * 2.0 - 1.0;
    nrm = normalize(nrm);

    // Base & refracted screen samples
    vec3 base_bg = sample_screen(SCREEN_UV); // untouched by CA
    vec2 screen_uv = SCREEN_UV + nrm.xy * refract_strength * mask;

    // --- Chromatic aberration ONLY on the refracted sample ---
    float ca_len = max(length(nrm.xy), 1e-5);
    vec2  ca_dir = nrm.xy / ca_len;

    vec2 ca_off;
    if (viewport_size.x > 0.0 && viewport_size.y > 0.0) {
        // pixel-accurate path (optional)
        vec2 px_to_uv = 1.0 / viewport_size;
        ca_off = ca_dir * px_to_uv * aberration_px * mask;
    } else {
        // UV-based fallback (default)
        ca_off = ca_dir * aberration_uv * mask;
    }

    // Refracted, per-channel shifted; G stays centered
    float r_ca = sample_screen(screen_uv + ca_off).r;
    float g_ca = sample_screen(screen_uv        ).g;
    float b_ca = sample_screen(screen_uv - ca_off).b;
    vec3  refracted_bg_plain = sample_screen(screen_uv);
    vec3  refracted_bg_ca    = vec3(r_ca, g_ca, b_ca);

    // Blend CA into *refracted* sample only (never touching the base)
    vec3 refracted_final = mix(refracted_bg_plain, refracted_bg_ca, clamp(aberration_mix, 0.0, 1.0));

    // Now mix base vs refracted inside the mask (CA only shows where refracted contributes)
    float refract_amount = mask * refract_mix;
    vec3  bg_out = mix(base_bg, refracted_final, refract_amount);

    // ---- Colorization on the result ----
    vec3 colored = mix(bg_out, bg_out * tint, clamp(tint_mul, 0.0, 1.0));
    colored = mix(colored, tint, clamp(tint_fill, 0.0, 1.0) * mask);

    // Emissive glow (independent of CA; still mask-gated)
    vec3 glow = tint * mask * strength;

    // Debug views
    if (show_uv) {
        ALBEDO   = vec3(fract(uv.x), fract(uv.y), 0.0);
        EMISSION = vec3(0.0);
        ALPHA    = alpha;
    } else if (show_mask) {
        ALBEDO   = vec3(0.0);
        EMISSION = vec3(mask);
        ALPHA    = alpha;
    } else {
        ALBEDO   = colored;
        EMISSION = glow;
        ALPHA    = alpha * mask;
    }
}
