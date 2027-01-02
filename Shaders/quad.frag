#version 450
layout(set = 0, binding = 1) uniform sampler2D atlas;
layout(location = 0) in vec2 uv;
layout(location = 1) in vec2 local;
layout(location = 2) flat in vec4 color;
layout(location = 3) flat in vec4 shape;
layout(location = 0) out vec4 o;
void main() {
    int mode = int(shape.w) & 15;
    float ring = floor(shape.w / 16.0);
    float a = 1.0;
    if (mode == 1) {
        a = texture(atlas, uv).r;
    } else if (mode == 2) {
        vec2 d = abs(local) - shape.xy + shape.z;
        float e = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - shape.z;
        if (ring > 0.0) e = abs(e + ring * 0.5) - ring * 0.5;
        a = clamp(0.5 - e, 0.0, 1.0);
    } else if (mode == 3) {
        o = texture(atlas, uv) * color;
        return;
    }
    if (a <= 0.0) discard;
    o = vec4(color.rgb, color.a * a);
}
