#version 450
// One instanced rectangle per element, in pixels.
struct Quad { vec4 rect; vec4 uv; uint color; uint mode; float radius; float extra; };
layout(set = 0, binding = 0) readonly buffer Quads { Quad q[]; } quads;
layout(push_constant) uniform P { vec2 screen; vec2 offset; } pc;
layout(location = 0) out vec2 uv;
layout(location = 1) out vec2 local;
layout(location = 2) flat out vec4 color;
layout(location = 3) flat out vec4 shape;
void main() {
    Quad q = quads.q[gl_InstanceIndex];
    vec2 c = vec2(gl_VertexIndex & 1, gl_VertexIndex >> 1);
    vec2 p = q.rect.xy + c * q.rect.zw + pc.offset;
    uv = mix(q.uv.xy, q.uv.zw, c);
    local = (c - 0.5) * q.rect.zw;
    color = unpackUnorm4x8(q.color);
    shape = vec4(q.rect.zw * 0.5, q.radius, float(q.mode) + q.extra * 16.0);
    gl_Position = vec4(p / pc.screen * 2.0 - 1.0, 0.0, 1.0);
}
