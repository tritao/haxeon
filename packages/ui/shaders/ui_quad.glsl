// Canonical NativeKit UI instanced quad shaders: solid-paint fills/analytical rounded rects (ui_fill),
// text glyphs (ui_glyph), and Gaussian box shadows (ui_shadow), drawn as instances of one unit quad
// (ADR 0010, section 6). Each instance carries its own color, parameters and clip, so neighbouring
// primitives of the same pipeline batch into a single draw.
//
// An instance is two triangles, (c0, c1, c2) and (c0, c2, c3), of its four corners as given.
//   corners  c0.xy, c1.xy | c2.xy, c3.xy, before placement
//   uv       fill/glyph: each corner's uv; shadow: its uv rectangle (left, top, right, bottom)
//            then its casting box (x, y, width, height)
//   color    fill: premultiplied paint color; shadow: straight color with opacity in alpha;
//            glyph: straight color (premultiplied for color glyphs)
//   params   fill: path fringe (multiplier, 0, 0, 0) or analytical rect (1/fringe, radius > 0, half_w, half_h);
//            glyph: (0, 0, -2 alpha mask | -3 distance field | -4 color, 0);
//            shadow: (offset x, offset y, sigma, spread)
//   clip     target pixels the primitive may paint (left, top, right, bottom; right/bottom exclusive),
//            stored as signed normalized 16-bit values (pixels / 32767)
//   radii    shadow only (location 7): casting box corner radii

@vs ui_paint_vs
layout(binding=0) uniform ui_paint_vs_params {
    vec4 value;
};
layout(location=0) in vec4 corners01;
layout(location=1) in vec4 corners23;
layout(location=2) in vec4 uv01;
layout(location=3) in vec4 uv23;
layout(location=4) in vec4 color0;
layout(location=5) in vec4 params0;
layout(location=6) in vec4 clip0;
layout(location=0) out vec2 uv;
layout(location=1) flat out vec4 color;
layout(location=2) flat out vec4 paint_params;
layout(location=3) flat out vec4 clip;
layout(location=4) out vec2 placed;
void main() {
    // Six vertices an instance: corners 0, 1, 2, then 0, 2, 3.
    int corner = gl_VertexIndex < 3 ? gl_VertexIndex : (gl_VertexIndex == 3 ? 0 : gl_VertexIndex - 2);
    vec2 position = corner == 0 ? corners01.xy
                  : (corner == 1 ? corners01.zw : (corner == 2 ? corners23.xy : corners23.zw));
    uv = corner == 0 ? uv01.xy : (corner == 1 ? uv01.zw : (corner == 2 ? uv23.xy : uv23.zw));
    color = color0;
    paint_params = params0;
    // Whole pixels as signed normalized 16-bit values: rounded back, exactly.
    clip = floor(clip0 * 32767.0 + 0.5);
    placed = position + value.zw;
    gl_Position = vec4(((placed.x / value.x) * 2.0) - 1.0,
                       1.0 - ((placed.y / value.y) * 2.0), 0.0, 1.0);
}
@end

@fs ui_fill_fs
layout(location=0) in vec2 uv;
layout(location=1) flat in vec4 color;
layout(location=2) flat in vec4 paint_params;
layout(location=3) flat in vec4 clip;
layout(location=4) in vec2 placed;
layout(location=0) out vec4 frag_color;

float rounded_rect_distance(vec2 local, vec2 half_extent, float radius) {
    vec2 q = abs(local) - (half_extent - vec2(radius));
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}

void main() {
    float coverage;
    if (paint_params.y > 0.0) {
        // Analytical axis-aligned rounded rectangle: uv is the local offset from box center,
        // paint_params = (1 / fringe, radius, half_width, half_height).
        float d = rounded_rect_distance(uv, paint_params.zw, paint_params.y);
        coverage = clamp(0.5 - d * paint_params.x, 0.0, 1.0);
    } else {
        // A premultiplied solid paint under the fringe coverage of its path, as path.glsl computes it.
        coverage = min(1.0, (1.0 - abs((uv.x * 2.0) - 1.0)) * paint_params.x) * min(1.0, uv.y);
    }
    vec4 paint = color * coverage;
    vec2 inside = step(clip.xy, placed) * (vec2(1.0) - step(clip.zw, placed));
    frag_color = paint * (inside.x * inside.y);
}
@end

@fs ui_glyph_fs
layout(binding=0) uniform texture2D tex;
layout(binding=0) uniform sampler smp;
layout(location=0) in vec2 uv;
layout(location=1) flat in vec4 color;
layout(location=2) flat in vec4 paint_params;
layout(location=3) flat in vec4 clip;
layout(location=4) in vec2 placed;
layout(location=0) out vec4 frag_color;

void main() {
    vec4 texel = texture(sampler2D(tex, smp), uv);
    float distance_width = max(fwidth(texel.x), 0.001);
    vec4 paint;
    if (paint_params.z > -3.5) {
        // An alpha-mask or distance-field glyph: its straight color under the atlas coverage, premultiplied.
        float coverage = paint_params.z > -2.5 ? texel.x
                                               : smoothstep(0.5 - distance_width, 0.5 + distance_width, texel.x);
        float alpha = color.a * coverage;
        paint = vec4(color.rgb * alpha, alpha);
    } else {
        // A color glyph: premultiplied texels tinted by its premultiplied color.
        paint = texel * color;
    }
    vec2 inside = step(clip.xy, placed) * (vec2(1.0) - step(clip.zw, placed));
    frag_color = paint * (inside.x * inside.y);
}
@end

@vs ui_shadow_vs
layout(binding=0) uniform ui_shadow_vs_params {
    vec4 value;
};
layout(location=0) in vec4 corners01;
layout(location=1) in vec4 corners23;
layout(location=2) in vec4 uv01;
layout(location=3) in vec4 uv23;
layout(location=4) in vec4 color0;
layout(location=5) in vec4 params0;
layout(location=6) in vec4 clip0;
layout(location=7) in vec4 radii0;
layout(location=0) out vec2 uv;
layout(location=1) flat out vec4 color;
layout(location=2) flat out vec4 params;
layout(location=3) flat out vec4 shape;
layout(location=4) flat out vec4 radii;
layout(location=5) flat out vec4 clip;
layout(location=6) out vec2 placed;
void main() {
    int corner = gl_VertexIndex < 3 ? gl_VertexIndex : (gl_VertexIndex == 3 ? 0 : gl_VertexIndex - 2);
    vec2 position = corner == 0 ? corners01.xy
                  : (corner == 1 ? corners01.zw : (corner == 2 ? corners23.xy : corners23.zw));
    uv = vec2(corner == 0 || corner == 3 ? uv01.x : uv01.z, corner < 2 ? uv01.y : uv01.w);
    shape = uv23;
    color = color0;
    params = params0;
    radii = radii0;
    clip = floor(clip0 * 32767.0 + 0.5);
    placed = position + value.zw;
    gl_Position = vec4(((placed.x / value.x) * 2.0) - 1.0,
                       1.0 - ((placed.y / value.y) * 2.0), 0.0, 1.0);
}
@end

@fs ui_shadow_fs
layout(location=0) in vec2 uv;
layout(location=1) flat in vec4 color;
layout(location=2) flat in vec4 params;
layout(location=3) flat in vec4 shape;
layout(location=4) flat in vec4 radii;
layout(location=5) flat in vec4 clip;
layout(location=6) in vec2 placed;
layout(location=0) out vec4 frag_color;

// Closed-form Gaussian-blurred rounded rectangle: exact erf integral across X,
// a short Gaussian-weighted quadrature across Y. Matches CSS box-shadow falloff
// (half intensity at the shape edge) without rendering an offscreen mask.
vec2 erf_approx(vec2 x) {
    vec2 s = sign(x);
    vec2 a = abs(x);
    x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    x *= x;
    return s - s / (x * x);
}

float gaussian(float x, float sigma) {
    return exp(-(x * x) / (2.0 * sigma * sigma)) / (2.50662827463 * sigma);
}

float shadow_row(float x, float y, float sigma, float corner, vec2 half_extent) {
    float delta = min(half_extent.y - corner - abs(y), 0.0);
    float curved = half_extent.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    vec2 integral = 0.5 + 0.5 * erf_approx((x + vec2(-curved, curved)) * (0.70710678 / sigma));
    return integral.y - integral.x;
}

float rounded_rect_distance(vec2 local, vec2 half_extent, float radius) {
    vec2 q = abs(local) - (half_extent - vec2(radius));
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}

// CSS spread adjustment: sharp corners stay sharp, small radii grow smoothly.
vec4 spread_radii(vec4 corner_radii, float spread) {
    if (spread <= 0.0)
        return max(corner_radii + vec4(spread), vec4(0.0));
    vec4 ratio = corner_radii / spread - vec4(1.0);
    vec4 small = corner_radii + vec4(spread) * (vec4(1.0) + ratio * ratio * ratio);
    vec4 grown = mix(small, corner_radii + vec4(spread), step(vec4(spread), corner_radii));
    return mix(vec4(0.0), grown, step(vec4(0.0001), corner_radii));
}

vec4 box_shadow() {
    vec4 base = shape;
    vec2 size = base.zw + vec2(2.0 * params.w);
    vec2 half_extent = size * 0.5;
    vec2 center = base.xy + vec2(params.x, params.y) + base.zw * 0.5;
    vec2 local = uv - center;
    vec4 shadow_radii = spread_radii(radii, params.w);
    float corner = local.x < 0.0 ? (local.y < 0.0 ? shadow_radii.x : shadow_radii.w)
                                 : (local.y < 0.0 ? shadow_radii.y : shadow_radii.z);
    corner = max(0.0, min(corner, min(half_extent.x, half_extent.y)));
    float sigma = params.z;
    float alpha;
    if (sigma <= 0.0001) {
        alpha = clamp(0.5 - rounded_rect_distance(local, half_extent, corner), 0.0, 1.0);
    } else {
        float low = local.y - half_extent.y;
        float high = local.y + half_extent.y;
        float start = clamp(-3.0 * sigma, low, high);
        float finish = clamp(3.0 * sigma, low, high);
        float step_size = (finish - start) / 4.0;
        float y = start + step_size * 0.5;
        alpha = 0.0;
        for (int index = 0; index < 4; index++) {
            alpha += shadow_row(local.x, local.y - y, sigma, corner, half_extent) *
                     gaussian(y, sigma) * step_size;
            y += step_size;
        }
    }
    // Outer shadows are clipped to outside the casting box, like CSS, so they
    // never show through translucent surfaces or where a surface is missing.
    vec2 box_half = base.zw * 0.5;
    vec2 box_local = uv - (base.xy + box_half);
    float box_corner = box_local.x < 0.0 ? (box_local.y < 0.0 ? radii.x : radii.w)
                                         : (box_local.y < 0.0 ? radii.y : radii.z);
    box_corner = max(0.0, min(box_corner, min(box_half.x, box_half.y)));
    alpha *= clamp(rounded_rect_distance(box_local, box_half, box_corner) + 0.5, 0.0, 1.0);
    return vec4(color.rgb * color.a * alpha, color.a * alpha);
}

void main() {
    vec4 paint = box_shadow();
    vec2 inside = step(clip.xy, placed) * (vec2(1.0) - step(clip.zw, placed));
    frag_color = paint * (inside.x * inside.y);
}
@end

@program ui_fill ui_paint_vs ui_fill_fs
@program ui_glyph ui_paint_vs ui_glyph_fs
@program ui_shadow ui_shadow_vs ui_shadow_fs
