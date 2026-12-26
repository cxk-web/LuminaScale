#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uProgress; // 0.0..1.0 sweep position
uniform float uTime;

out vec4 fragColor;

void main() {
    vec2 uv = FlutterFragCoord().xy / max(uSize, vec2(1.0));

    // Sweeping vertical neural enhancement beam
    float beamX = mod(uTime * 0.45, 1.3) - 0.15;
    float dist = abs(uv.x - beamX);
    float core = exp(-dist * 90.0);
    float halo = exp(-dist * 14.0);

    // Subtle hexagonal/grid shimmer along the beam
    float gridY = 0.5 + 0.5 * sin(uv.y * 85.0 - uTime * 6.0);
    float gridX = 0.5 + 0.5 * sin(uv.x * 85.0 + uTime * 4.0);
    float shimmer = halo * (0.25 + 0.75 * gridY * gridX);

    vec3 cyan = vec3(0.22, 0.85, 1.0);
    vec3 violet = vec3(0.62, 0.42, 1.0);
    vec3 beamColor = mix(cyan, violet, uv.y);

    // Progress fill curtain
    float curtain = smoothstep(uProgress + 0.004, uProgress - 0.004, uv.x) * 0.08;
    float alpha = clamp(core * 0.75 + shimmer * 0.28 + curtain, 0.0, 0.88);

    fragColor = vec4(beamColor * (core * 1.2 + shimmer * 0.7 + 0.25), alpha);
}
