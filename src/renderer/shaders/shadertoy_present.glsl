// Internal passthrough "present" shader.
//
// When custom shaders are active, every user pass renders into an
// offscreen history texture (so that it can be fed back to that same
// shader as iChannel1 on the next frame). That means the final user
// pass no longer renders directly to the frame target; this shader is
// appended to the pipeline list to copy the last pass's output to the
// frame target. It is not user-configurable and never sees iChannel1.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iChannel0, fragCoord.xy / iResolution.xy);
}
