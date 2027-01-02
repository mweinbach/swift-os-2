#version 450
layout(location = 0) in vec4 c;
layout(location = 0) out vec4 o;
layout(push_constant) uniform P { vec4 xform; vec2 screen; float time; float pad; } pc;
void main() {
    vec2 uv = gl_FragCoord.xy / pc.screen;
    vec2 p = (gl_FragCoord.xy - 0.5 * pc.screen) / pc.screen.y;
    float w = 0.0;
    for (int i = 1; i < 5; i++) {
        float k = float(i);
        w += sin(p.x * 3.0 * k + pc.time * (0.6 + 0.2 * k) + sin(p.y * 4.0 + pc.time)) / k;
    }
    vec3 top = vec3(0.05, 0.07, 0.16), low = vec3(0.30, 0.10, 0.28);
    vec3 col = mix(top, low, uv.y) + vec3(0.10, 0.06, 0.12) * w;
    float r = length(p - vec2(0.45 * sin(pc.time * 0.7), 0.1));
    col += vec3(0.95, 0.53, 0.24) * 0.35 * exp(-r * 5.0);
    o = vec4(col * c.rgb, 1.0);
}
