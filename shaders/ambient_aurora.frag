#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uTime;
uniform float uIsDark;

out vec4 fragColor;

void main() {
    vec2 uv = FlutterFragCoord().xy / max(uSize, vec2(1.0));
    float t = uTime * 0.22;

    // Smooth dual-orb ambient aurora motion
    vec2 p1 = vec2(0.22 + 0.14 * sin(t * 1.1), 0.25 + 0.10 * cos(t * 0.9));
    vec2 p2 = vec2(0.78 + 0.12 * cos(t * 0.8), 0.72 + 0.14 * sin(t * 1.2));
    vec2 p3 = vec2(0.52 + 0.18 * sin(t * 0.6 + 1.5), 0.45 + 0.12 * cos(t * 0.7));

    float d1 = exp(-3.4 * length(uv - p1));
    float d2 = exp(-3.2 * length(uv - p2));
    float d3 = exp(-4.0 * length(uv - p3));

    vec3 darkBase = vec3(0.043, 0.051, 0.078);   // #0B0D14
    vec3 darkC1   = vec3(0.11, 0.36, 0.62);      // Electric Cyan-Blue
    vec3 darkC2   = vec3(0.36, 0.16, 0.58);      // Deep Violet
    vec3 darkC3   = vec3(0.06, 0.46, 0.48);      // Teal accent

    vec3 lightBase = vec3(0.955, 0.965, 0.985);  // #F4F6FB
    vec3 lightC1   = vec3(0.68, 0.84, 0.98);
    vec3 lightC2   = vec3(0.84, 0.76, 0.98);
    vec3 lightC3   = vec3(0.72, 0.93, 0.92);

    vec3 darkCol = darkBase + d1 * darkC1 * 0.34 + d2 * darkC2 * 0.30 + d3 * darkC3 * 0.22;
    vec3 lightCol = lightBase - (1.0 - d1) * 0.015 + d1 * (lightC1 - lightBase) * 0.45
                    + d2 * (lightC2 - lightBase) * 0.40 + d3 * (lightC3 - lightBase) * 0.30;

    vec3 col = mix(lightCol, darkCol, uIsDark);
    fragColor = vec4(col, 1.0);
}
