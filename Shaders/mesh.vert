#version 450
layout(location = 0) in vec2 pos;
layout(location = 1) in vec4 col;
layout(location = 0) out vec4 c;
layout(push_constant) uniform P { vec4 xform; } pc;
void main() { c = col; gl_Position = vec4(pos * pc.xform.xy + pc.xform.zw, 0.5, 1.0); }
