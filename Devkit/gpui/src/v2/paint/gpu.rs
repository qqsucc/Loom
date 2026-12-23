// GPU-only compositing. Isolated groups render into private Metal textures and
// are composited with a custom pass, and gradients are evaluated per pixel, so
// animation frames never wait on the GPU, read pixels back or upload bitmaps.
use super::*;
use gpui::CustomPass;
use gpui_renderer_metal::BackdropBlur;
use objc2::{rc::Retained, runtime::ProtocolObject};
use objc2_metal::MTLTexture;

pub(in crate::v2) type GpuTexture = Retained<ProtocolObject<dyn MTLTexture>>;

const COMMON: &str = r#"
#include <metal_stdlib>
using namespace metal;

struct LoomOut {
    float4 position [[position]];
    float2 uv;
    float2 local;
};

constant float LOOM_CONTINUOUS_REACH = 1.528665;

static float loom_continuous_corner(float2 d, float2 h, float rad) {
    const float extension = LOOM_CONTINUOUS_REACH - 1.;
    float2 circle = d / rad + 1.;
    float2 bend = saturate((1.14 - extension - circle) / 1.14);
    float2 bend_squared = bend * bend;
    float2 curve = max(0., circle + bend_squared * (0.28182 + bend * (0.672913 - 0.426068 * bend_squared)));
    float2 curve_slope = 1. - bend * (0.494421 + bend * (1.770824 - 1.868719 * bend_squared));
    float2 arc = max(0., circle);
    float2 blend = saturate((h / rad - 1.) / extension);
    float2 squares = mix(arc * arc, curve * curve, blend);
    float2 slopes = mix(arc, curve * curve_slope, blend) / rad;
    float square = squares.x + squares.y;
    return square == 0. ? max(d.x, d.y) : (square - sqrt(square)) / (slopes.x + slopes.y);
}

static float loom_rrect(float2 p, float4 r, float4 radii, bool continuous) {
    float2 h = r.zw * 0.5;
    float2 q = p - (r.xy + h);
    float rad = q.x < 0. ? (q.y < 0. ? radii.x : radii.w) : (q.y < 0. ? radii.y : radii.z);
    if (continuous && rad > 0.) {
        return saturate(0.5 - loom_continuous_corner(abs(q) - h, h, rad));
    }
    float2 d = abs(q) - h + rad;
    float dist = length(max(d, 0.)) + min(max(d.x, d.y), 0.) - rad;
    float2 n = rad > 0. && d.x > 0. && d.y > 0. ? normalize(d) : float2(1., 0.);
    return saturate(0.5 - dist / (n.x + n.y));
}

// Six vertices of [ndc.x, ndc.y, u, v, device.x, device.y].
vertex LoomOut loom_layer_vertex(uint id [[vertex_id]], constant float *v [[buffer(5)]]) {
    constant float *p = v + id * 6;
    LoomOut o;
    o.position = float4(p[0], p[1], 0., 1.);
    o.uv = float2(p[2], p[3]);
    o.local = float2(p[4], p[5]);
    return o;
}

"#;

const LAYER: &str = r#"
// u: opacity, mask, rounded (2 when continuous), clip x y w h, radii tl tr br bl, mask uv offset.
fragment float4 loom_layer_fragment(LoomOut in [[stage_in]], constant float *u [[buffer(4)]],
        texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]], sampler s [[sampler(0)]]) {
    float4 c = a.sample(s, in.uv) * u[0];
    if (u[1] > 0.5) {
        c *= b.sample(s, in.uv + float2(u[11], u[12])).a;
    }
    if (u[2] > 0.5) {
        c *= loom_rrect(in.local, float4(u[3], u[4], u[5], u[6]), float4(u[7], u[8], u[9], u[10]), u[2] > 1.5);
    }
    return c;
}

fragment float4 loom_shadow_fragment(LoomOut in [[stage_in]], constant float *u [[buffer(4)]],
        texture2d<float> a [[texture(0)]], sampler s [[sampler(0)]]) {
    float2 uv = in.uv - clamp(in.uv - float2(u[17], u[18]), 0., float2(u[19], u[20]));
    float alpha = a.sample(s, uv).a * u[0] * u[16];
    return float4(float3(u[13], u[14], u[15]) * alpha, alpha);
}
"#;

const GRADIENT: &str = r#"
vertex LoomOut loom_gradient_vertex(uint id [[vertex_id]], constant float *u [[buffer(4)]]) {
    float2 corner = float2((id == 1 || id == 4 || id == 5) ? 1. : 0., (id == 2 || id == 3 || id == 5) ? 1. : 0.);
    LoomOut o;
    o.position = float4(corner.x * 2. - 1., 1. - corner.y * 2., 0., 1.);
    o.uv = corner;
    o.local = corner * float2(u[2], u[3]);
    return o;
}

// u: kind, alpha, w, h, start x y, end x y, radii tl tr br bl, count, continuous,
// then count stops of [location, r, g, b, a] with straight alpha.
fragment float4 loom_gradient_fragment(LoomOut in [[stage_in]], constant float *u [[buffer(4)]]) {
    float2 p = in.uv - float2(u[4], u[5]);
    float2 d = float2(u[6] - u[4], u[7] - u[5]);
    int kind = int(u[0]);
    float t = 0.;
    if (kind == 4) {
        float len = dot(d, d);
        t = len > 0. ? dot(p, d) / len : 0.;
    } else if (kind == 64) {
        t = (d.x != 0. && d.y != 0.) ? length(p / d) : 0.;
    } else {
        const float tau = 6.28318530717958647692;
        float a = atan2(p.y, p.x) - atan2(d.y, d.x);
        t = (a - tau * floor(a / tau)) / tau;
    }
    int n = int(u[12]);
    constant float *stops = u + 14;
    int upper = 0;
    while (upper < n && stops[upper * 5] <= t) {
        upper++;
    }
    int lo = max(upper - 1, 0);
    int hi = min(upper, n - 1);
    constant float *a = stops + lo * 5;
    constant float *b = stops + hi * 5;
    float f = b[0] > a[0] ? (t - a[0]) / (b[0] - a[0]) : 0.;
    float4 c = mix(float4(a[1], a[2], a[3], a[4]), float4(b[1], b[2], b[3], b[4]), f);
    float cover = loom_rrect(in.local, float4(0., 0., u[2], u[3]), float4(u[8], u[9], u[10], u[11]), u[13] > 0.5);
    return float4(c.rgb * c.a, c.a) * (u[1] * cover);
}

"#;

const EFFECTS: &str = r#"
static float loom_rim(float2 p, float4 r, float4 radii, bool continuous, float width) {
    float2 h = r.zw * 0.5;
    float2 q = p - (r.xy + h);
    float rad = q.x < 0. ? (q.y < 0. ? radii.x : radii.w) : (q.y < 0. ? radii.y : radii.z);
    float2 d = abs(q) - h + rad;
    float dist = continuous && rad > 0. ? loom_continuous_corner(d - rad, h, rad) : length(max(d, 0.)) + min(max(d.x, d.y), 0.) - rad;
    float up = d.x > 0. && d.y > 0. && rad > 0. ? d.y / length(d) : float(d.y >= d.x);
    return saturate(0.5 + dist + width) * up;
}

static float3 loom_decode(float3 c) {
    return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045);
}

static float3 loom_encode(float3 c) {
    return select(1.055 * pow(c, 1. / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
}

vertex LoomOut loom_backdrop_vertex(uint id [[vertex_id]]) {
    float2 corner = float2((id == 1 || id == 4 || id == 5) ? 1. : 0., (id == 2 || id == 3 || id == 5) ? 1. : 0.);
    LoomOut o;
    o.position = float4(corner.x * 2. - 1., 1. - corner.y * 2., 0., 1.);
    o.uv = corner;
    o.local = corner;
    return o;
}

fragment float4 loom_backdrop_fragment(LoomOut in [[stage_in]], constant float *u [[buffer(4)]],
        constant float4 &area [[buffer(6)]], texture2d<float> below [[texture(0)]], sampler s [[sampler(0)]]) {
    float2 p = in.position.xy;
    float4 c = area.z > 0. ? below.sample(s, (p - area.xy) / area.zw) : float4(0.);
    float3 color = c.a > 0. ? c.rgb / c.a : float3(0.);
    float gray = dot(color, float3(0.2126, 0.7152, 0.0722));
    color = saturate(u[3] + (u[4] + u[5] * gray) * gray + u[1] * (color - gray));
    if (u[2] > 0.5) {
        color = loom_encode(color);
    }
    color = mix(color, float3(u[6], u[7], u[8]), u[9]);
    color = mix(float3(u[10], u[11], u[12]), color, c.a);
    float4 bounds = float4(u[13], u[14], u[15], u[16]);
    float4 radii = float4(u[17], u[18], u[19], u[20]);
    if (u[21] > 0.) {
        color = mix(color, float3(1.), u[21] * c.a * loom_rim(p, bounds, radii, u[23] > 0.5, u[22]));
    }
    float cover = loom_rrect(p, bounds, radii, u[23] > 0.5);
    return float4(color, 1.) * (u[0] * cover);
}

fragment float4 loom_blend_fragment(LoomOut in [[stage_in]], constant float *u [[buffer(4)]],
        constant float4 &area [[buffer(6)]], texture2d<float> below [[texture(0)]],
        texture2d<float> a [[texture(1)]], sampler s [[sampler(0)]]) {
    float4 c = a.sample(s, in.uv) * u[0];
    if (u[2] > 0.5) {
        c *= loom_rrect(in.local, float4(u[3], u[4], u[5], u[6]), float4(u[7], u[8], u[9], u[10]), u[2] > 1.5);
    }
    float4 d = area.z > 0. ? below.sample(s, (in.position.xy - area.xy) / area.zw) : float4(0.);
    if (c.a <= 0. || d.a <= 0.) {
        return c;
    }
    float3 top = saturate(c.rgb / c.a);
    float3 base = saturate(d.rgb / d.a);
    if (u[13] < 0.5 || d.a < 0.999) {
        float3 mixed = (1. - 2. * top) * base * base + 2. * base * top;
        return float4(c.rgb * (1. - d.a) + c.a * d.a * mixed, c.a);
    }
    top = loom_decode(top);
    base = loom_decode(base);
    float3 curve = select(sqrt(base), ((16. * base - 12.) * base + 4.) * base, base <= 0.25);
    float3 mixed = select(base + (2. * top - 1.) * (curve - base),
                          base - (1. - 2. * top) * base * (1. - base), top <= 0.5);
    return float4(loom_encode(mix(base, mixed, c.a)), 1.);
}

"#;

/// GPUI hashes a custom pass's source on every draw to find its pipeline, so
type Shaders = std::sync::LazyLock<&'static str>;

static LAYER_SHADERS: Shaders = Shaders::new(|| stripped(LAYER));
static GRADIENT_SHADERS: Shaders = Shaders::new(|| stripped(GRADIENT));
static EFFECTS_SHADERS: Shaders = Shaders::new(|| stripped(EFFECTS));

fn stripped(source: &str) -> &'static str {
    let mut out = String::new();
    for line in COMMON.lines().chain(source.lines()) {
        let line = line.trim();
        if line.is_empty() || line.starts_with("//") {
            continue;
        }
        out.push_str(line);
        out.push('\n');
    }
    out.leak()
}

/// The largest stop count that fits the custom pass uniform limit.
pub(super) const MAX_GPU_STOPS: usize = (1023 - 14) / 5;

fn ndc(bounds: Rect, x: f32, y: f32) -> [f32; 2] {
    [
        (x - bounds.left().0) / bounds.size.width.0 * 2. - 1.,
        1. - (y - bounds.top().0) / bounds.size.height.0 * 2.,
    ]
}

pub(super) struct Layer<'a> {
    pub content: &'a GpuTexture,
    pub mask: Option<&'a GpuTexture>,
    /// Device positions of the texture's top-left, top-right, bottom-right
    /// and bottom-left corners.
    pub corners: [[f32; 2]; 4],
    pub bounds: Rect,
    /// Texture coordinates of the corners' rectangle, and the offset of the
    /// mask from the content when both share a texture.
    pub uv: [f32; 4],
    pub mask_offset: [f32; 2],
    pub opacity: f32,
    pub rounded: Option<Shape>,
    pub style: Style,
}

#[derive(Clone, Copy)]
pub(super) enum Style {
    Normal,
    Blend(u32),
    /// A color, and where and how far the texture repeats its middle.
    Shadow(u32, [f32; 4]),
}

pub(super) fn layer(
    renderer: &mut MetalRenderer,
    scene: &mut Scene,
    state: State,
    layer: Layer,
) -> Result<()> {
    let mut vertices = [0f32; 36];
    let [u0, v0, u1, v1] = layer.uv;
    let uv = [[u0, v0], [u1, v0], [u1, v1], [u0, v1]];
    for (n, corner) in [0, 1, 3, 1, 2, 3].into_iter().enumerate() {
        let [x, y] = layer.corners[corner];
        let [nx, ny] = ndc(layer.bounds, x, y);
        vertices[n * 6..n * 6 + 6].copy_from_slice(&[nx, ny, uv[corner][0], uv[corner][1], x, y]);
    }
    let mut uniforms = [0f32; 21];
    uniforms[11..13].copy_from_slice(&layer.mask_offset);
    uniforms[0] = layer.opacity;
    uniforms[1] = layer.mask.is_some() as u32 as f32;
    if let Some(Shape {
        bounds: clip,
        radii: r,
        curve,
    }) = layer.rounded
    {
        uniforms[2..11].copy_from_slice(&[
            1. + curve as u32 as f32,
            clip.left().0,
            clip.top().0,
            clip.size.width.0,
            clip.size.height.0,
            r.top_left.0,
            r.top_right.0,
            r.bottom_right.0,
            r.bottom_left.0,
        ]);
    }
    let (source, fragment) = match layer.style {
        Style::Normal => (*LAYER_SHADERS, "loom_layer_fragment"),
        Style::Blend(mode) => {
            uniforms[13] = mode as f32;
            (*EFFECTS_SHADERS, "loom_blend_fragment")
        }
        Style::Shadow(color, repeated) => {
            uniforms[13..17].copy_from_slice(&components(color));
            uniforms[17..21].copy_from_slice(&repeated);
            (*LAYER_SHADERS, "loom_shadow_fragment")
        }
    };
    let pass = CustomPass {
        bounds: layer.bounds,
        content_mask: state.mask(),
        source,
        vertex: "loom_layer_vertex",
        fragment,
        uniforms: &uniforms,
        vertices: &vertices,
        vertex_count: 6,
    };
    if let Style::Blend(_) = layer.style {
        let content = Some(layer.content.clone());
        return renderer.paint_backdrop(scene, pass, BackdropBlur::default(), content);
    }
    renderer.paint_inputs(
        scene,
        pass,
        [
            Some(layer.content.clone()),
            Some(layer.mask.unwrap_or(layer.content).clone()),
        ],
    )
}

fn components(color: u32) -> [f32; 4] {
    color.to_be_bytes().map(|c| c as f32 / 255.)
}

pub(super) fn backdrop(
    renderer: &mut MetalRenderer,
    scene: &mut Scene,
    state: State,
    item: &Record,
) -> Result<()> {
    let p = item.p;
    let Shape {
        bounds,
        radii,
        curve,
    } = state.shape(item);
    if bounds.is_empty() || !bounds.intersects(&state.clip) || state.alpha <= 0. {
        return Ok(());
    }
    let [blur, chroma, level, slope, bend] = floats(p, 32);
    let linear = word(p, 60) != 0;
    let scale = state.matrix.sx.min(state.matrix.sy);
    let mut uniforms = [0f32; 24];
    uniforms[..6].copy_from_slice(&[
        state.alpha,
        chroma,
        linear as u32 as f32,
        level,
        slope,
        bend,
    ]);
    uniforms[6..10].copy_from_slice(&components(word(p, 52)));
    uniforms[10..13].copy_from_slice(&components(word(p, 56))[..3]);
    uniforms[13..].copy_from_slice(&[
        bounds.left().0,
        bounds.top().0,
        bounds.size.width.0,
        bounds.size.height.0,
        radii.top_left.0,
        radii.top_right.0,
        radii.bottom_right.0,
        radii.bottom_left.0,
        floats::<1>(p, 64)[0],
        scale,
        curve as u32 as f32,
    ]);
    renderer.paint_backdrop(
        scene,
        CustomPass {
            bounds,
            content_mask: state.mask(),
            source: *EFFECTS_SHADERS,
            vertex: "loom_backdrop_vertex",
            fragment: "loom_backdrop_fragment",
            uniforms: &uniforms,
            vertices: &[],
            vertex_count: 6,
        },
        BackdropBlur {
            sigma: (blur.max(0.) * scale).min(512.),
            linear,
        },
        None,
    )
}

/// Paints opcode 4, 64 or 65 with a per-pixel shader. Returns false when the
/// gradient has more stops than fit in the uniforms.
pub(super) fn gradient(
    renderer: &mut MetalRenderer,
    scene: &mut Scene,
    state: State,
    item: &Record,
    uniforms: &mut Vec<f32>,
) -> Result<bool> {
    let p = item.p;
    let count = word(p, 48) as usize;
    if count > MAX_GPU_STOPS {
        return Ok(false);
    }
    let Shape {
        bounds,
        radii,
        curve,
    } = state.shape(item);
    if bounds.is_empty() || !bounds.intersects(&state.clip) || state.alpha <= 0. {
        return Ok(true);
    }
    uniforms.clear();
    uniforms.extend([
        item.op as f32,
        state.alpha,
        bounds.size.width.0,
        bounds.size.height.0,
    ]);
    uniforms.extend(floats::<4>(p, 32));
    uniforms.extend([
        radii.top_left.0,
        radii.top_right.0,
        radii.bottom_right.0,
        radii.bottom_left.0,
        count as f32,
        curve as u32 as f32,
    ]);
    for stop in p[52..].as_chunks::<8>().0 {
        let [r, g, b, a] = word(stop, 4).to_be_bytes();
        uniforms.extend([
            scalar(stop, 0),
            r as f32 / 255.,
            g as f32 / 255.,
            b as f32 / 255.,
            a as f32 / 255.,
        ]);
    }
    renderer.paint_inputs(
        scene,
        CustomPass {
            bounds,
            content_mask: state.mask(),
            source: *GRADIENT_SHADERS,
            vertex: "loom_gradient_vertex",
            fragment: "loom_gradient_fragment",
            uniforms,
            vertices: &[],
            vertex_count: 6,
        },
        [None, None],
    )?;
    Ok(true)
}
