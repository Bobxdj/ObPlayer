#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uTime;
uniform float uBass;
uniform float uMid;
uniform float uTreble;
uniform vec4 uAccent;

out vec4 fragColor;

mat2 rot2(float a) {
  float c = cos(a);
  float s = sin(a);
  return mat2(c, -s, s, c);
}

void main() {
  vec2 fragCoord = FlutterFragCoord().xy;
  vec2 uv = (fragCoord - 0.5 * uSize) / max(min(uSize.x, uSize.y), 1.0);

  // Beat-reactive warp & kaleidoscopic rotation (MilkDrop-inspired polar flow)
  float r = length(uv);
  float angle = atan(uv.y, uv.x);
  float swirl = angle + 0.65 * sin(r * 4.5 - uTime * 0.9) + uBass * 0.85;
  vec2 p = vec2(cos(swirl), sin(swirl)) * r;
  p *= rot2(uTime * 0.14 + uMid * 0.35);

  float wave1 = sin(p.x * 7.0 + uTime * 1.1 + uBass * 3.0);
  float wave2 = cos(p.y * 7.0 - uTime * 0.8 + uMid * 2.5);
  float rings = sin(r * (14.0 + uTreble * 8.0) - uTime * 2.4 - uBass * 4.0);

  float energy = 0.5 + 0.5 * (wave1 * wave2 + rings * 0.65);
  float glow = exp(-r * (1.8 - uBass * 0.55)) * (0.45 + 0.55 * energy);

  vec3 baseAccent = uAccent.rgb;
  vec3 compColor = vec3(baseAccent.b, baseAccent.r * 0.85, baseAccent.g * 0.95);
  vec3 col = mix(baseAccent * 0.35, compColor, clamp(energy, 0.0, 1.0));
  col += vec3(0.9, 0.95, 1.0) * pow(clamp(glow, 0.0, 1.0), 3.0) * (0.35 + uTreble * 0.65);

  // Edge vignette so Theater Mode text/lyrics stay legible
  float vignette = smoothstep(1.15, 0.2, r);
  float alpha = clamp(glow * vignette * 0.72, 0.0, 0.78);
  fragColor = vec4(col * alpha, alpha);
}
