#version 460 core
#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uRadius;
uniform float uTime;
uniform float uBass;
uniform vec4 uAccent;

out vec4 fragColor;

float sdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

void main() {
  vec2 fragCoord = FlutterFragCoord().xy;
  vec2 halfSize = uSize * 0.5;
  vec2 p = fragCoord - halfSize;

  float dist = sdRoundedBox(p, halfSize, uRadius);
  if (dist > 0.0) {
    fragColor = vec4(0.0);
    return;
  }

  // Distance inward from edge (0.0 at border, positive inside)
  float edgeDist = -dist;
  vec2 uv = fragCoord / max(uSize, vec2(1.0));

  // Subtle edge refraction band (14px inward)
  float refractBand = exp(-edgeDist * 0.14);
  float wave = sin(uv.x * 12.0 + uTime * 0.9) * cos(uv.y * 8.0 - uTime * 0.7);
  float caustic = (0.5 + 0.5 * wave) * refractBand * (0.14 + uBass * 0.12);

  // Directional top-left -> bottom-right specular sheen
  vec2 dir = normalize(vec2(-0.7, -0.7));
  float spec = clamp(dot(normalize(p + vec2(0.0001)), dir) * 0.5 + 0.5, 0.0, 1.0);
  float rim = smoothstep(2.2, 0.0, edgeDist) * (0.12 + 0.28 * spec);

  // Subtle chromatic dispersion near edge
  vec3 tint = mix(vec3(0.85, 0.92, 1.0), uAccent.rgb, 0.45);
  vec3 color = tint * (caustic + rim);
  float alpha = clamp(caustic * 0.65 + rim, 0.0, 0.42);

  fragColor = vec4(color * alpha, alpha);
}
