/// `jellyfishField` ray-marches web's `login-dither-visual.tsx` jellyfish once per character cell;
/// `jellyfishGlyphs` sets each cell as a character, or a filled block where the body is dense.
enum LoginJellyfishShader {
  /// Sparse to dense, in the order the atlas is drawn.
  static let characters = Array(" .:;!toSX%#8")

  // Metal's top-left fragment origin is flipped back to GL's bottom-left in `frag`;
  // `ss` is GLSL's smoothstep, which is also called with reversed edges.
  static let source = """
  #include <metal_stdlib>
  using namespace metal;

  struct Uniforms { float4 ink; float4 tentacle; float4 tip; float2 grid; float2 pointer; float time; float age; float cell; float building; };
  struct Out { float4 position [[position]]; };

  vertex Out jellyfishVertex(uint id [[vertex_id]]) {
    const float2 p[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    Out out; out.position = float4(p[id], 0, 1); return out;
  }

  static float ss(float a, float b, float x) { float k = clamp((x - a) / (b - a), 0.0, 1.0); return k * k * (3.0 - 2.0 * k); }
  static float2x2 rot(float a) { float c = cos(a), s = sin(a); return float2x2(float2(c, -s), float2(s, c)); }
  static float hash(float2 p) { return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }
  // One stroke: a quick contraction, then a slow release.
  static float beat(float t) { float k = fract(t / 2.6); return ss(0., .3, k) * (1. - ss(.3, 1., k)); }

  // The body swims up and to the left. `LoginJellyfishBuild.place` inverts this and the bend in `map`.
  static float3 swim(float3 p, float t) {
    p += float3(.6, .2, 0.);
    p.xy = rot(.72 + .05 * sin(t * .6)) * p.xy;
    p.y -= .16 * beat(t - .35);
    return p;
  }

  static float bell(float3 p, float t) {
    float pu = 1.07 - .2 * beat(t); float3 q = p; q.xz /= pu; q.y *= pu;
    float3 e = q * float3(1., 1.3, 1.);
    float d = max((length(e) - 1.) / 1.3, -(q.y + .05));
    d = max(d, -((length(e - float3(0., -.16, 0.)) - .84) / 1.3));
    d += .025 * sin(atan2(q.z, q.x) * 12. + t * 3.) * ss(.25, -.05, q.y);
    return d;
  }

  // Tentacles are wider than web's: a cell is coarser than their tips.
  static float tent(float3 p, float t) {
    float d = 1e5;
    for (int i = 0; i < 8; i++) {
      float fi = float(i); float a = fi * .785 + .3; float y = clamp(-p.y, 0., 2.8);
      float2 o = float2(cos(a), sin(a)) * (.62 - y * .08) + float2(sin(y * 2.3 - t * 2. + fi), cos(y * 2. - t * 1.6 + fi * 1.3)) * .13 * y;
      d = min(d, length(p - float3(o.x, -y, o.y)) - .075 * (1. - y / 3.6));
    }
    float y = clamp(-p.y, 0., 1.8);
    d = min(d, length(p - float3(sin(y * 3. - t * 1.5) * .12 * y, -y, cos(y * 2.5 - t * 1.3) * .1 * y)) - .15 * (1. - y / 2.));
    return d;
  }

  static float map(float3 p, float t, float2 m) {
    p = swim(p, t);
    float tail = clamp(-p.y, 0., 3.); p.x -= (.07 + .03 * sin(t * 1.2 - tail)) * tail * tail;
    p.xz = rot((m.x - .5) * 1.4 + .3 * sin(t * .4)) * p.xz;
    p.yz = rot(.24 + (m.y - .5) * .6) * p.yz;
    // The bell is 15% larger than web's; the tentacles keep their size.
    return min(bell(p / 1.15, t) * 1.15, tent(p, t));
  }

  // x: density, y: fade towards the edges, z: 1 on the body, w: distance down it (-1 crown, 0 rim, 3 tips).
  fragment float4 jellyfishField(Out in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    float t = u.time; float2 r = u.grid; float2 m = u.pointer;
    float2 frag = float2(in.position.x, r.y - in.position.y);
    float2 sp = frag / r;
    float2 uv = (frag - .5 * r) / r.y * 1.24;
    float3 ro = float3(0., -.95, 7.4), rd = normalize(float3(uv, -1.7));
    float d = 0., hit = 0.;
    for (int i = 0; i < 110; i++) { float h = map(ro + rd * d, t, m); if (h < .002) { hit = 1.; break; } d += h * .6; if (d > 13.) break; }
    float L = .01 + .035 * (1. - sp.y) + .02 * sin(sp.x * 9. + t * .4 + sin(sp.y * 7. - t * .3) * 2.);
    float3 p = ro + rd * d;
    if (hit > .5) {
      float2 e = float2(.003, 0.);
      float3 n = normalize(float3(map(p + e.xyy, t, m) - map(p - e.xyy, t, m), map(p + e.yxy, t, m) - map(p - e.yxy, t, m), map(p + e.yyx, t, m) - map(p - e.yyx, t, m)));
      float dif = max(dot(n, normalize(float3(-.5, .8, .6))), 0.);
      float rim = pow(1. - max(dot(n, -rd), 0.), 2.);
      L = .16 + .72 * dif + .5 * rim;
    }
    float fade = clamp((1. - length((sp - float2(.5, .54)) / float2(.56, .52))) / .54, 0., 1.) * ss(0., .1, 1. - sp.y);
    return float4(L, fade, hit, hit > .5 ? -swim(p, t).y : 0.);
  }

  // `marks`, per cell while building: when it was uncovered, its slice's shift, and its frame's treatment.
  fragment float4 jellyfishGlyphs(Out in [[stage_in]], constant Uniforms &u [[buffer(0)]], constant float4 *marks [[buffer(1)]],
      texture2d<float> field [[texture(0)]], texture2d<float> atlas [[texture(1)]]) {
    float2 home = floor(in.position.xy / u.cell), c = home, f = fract(in.position.xy / u.cell);
    float columns = u.grid.x, treatment = 0.;
    bool building = u.building > .5, print = false, fresh = false;
    #define MARK(k) marks[uint(k.y * columns + k.x)]
    if (building) {
      float4 mark = MARK(home); treatment = mark.z;
      if (treatment == 3.) { c = floor(c / 2.) * 2.; f = fract(in.position.xy / (u.cell * 2.)); }
      c.x = clamp(c.x - mark.y, 0., columns - 1.);
    }
    float4 s = field.read(uint2(c));
    if (building && s.z < .5 && any(home != c)) {
      // A shifted slice leaves a faint print where it was.
      float4 was = field.read(uint2(home));
      if (was.z > .5 && MARK(home).x < u.age) { s = was; c = home; print = true; }
    }
    bool body = s.z > .5;
    float n = hash(c + floor(u.time * 2.5 + hash(c) * 7.) * .37), scramble = hash(c + floor(u.age * 30.));
    float L = body ? s.x + (n - .5) * .16 : s.x * 2.2 * step(.8, n);
    if (building) {
      float own = u.age - MARK(c).x;
      if (!body) L *= step(.6 + hash(c + 9.) * .4, u.age);
      else if (own < 0.) return 0.;
      else if (own < .06 + hash(c + 3.) * .08) { fresh = true; L = .2 + .7 * scramble; }
      if (body && treatment == 1.) { L = max(L, .62); fresh = true; }
      if (body && treatment == 2.) L = .12 + .4 * scramble;
      if (print) { L = min(L, .22); fresh = true; }
    }
    constexpr sampler linear(filter::linear);
    float k = clamp(floor(L * 13.), 0., 11.);
    float glyph = atlas.sample(linear, float2((k + f.x) / 12., f.y)).r;
    bool block = body && L >= .56;
    float on = block ? step(1. / u.cell, min(f.x, f.y)) * (1. - glyph) : glyph;
    float tone = block ? mix(.78, 1., clamp((L - .56) / .25, 0., 1.)) : mix(.6, 1., clamp(L / .5, 0., 1.));
    float3 color = u.ink.rgb;
    if (body) color = mix(mix(color, u.tentacle.rgb, ss(-.55, .7, s.w)), u.tip.rgb, ss(1., 2.6, s.w));
    if (fresh) color = u.tentacle.rgb;
    return float4(color, 1.) * (on * tone * (body ? min(1., s.y * 2.6) * ss(0., 9., columns - c.x) : s.y * .4));
  }
  """
}
