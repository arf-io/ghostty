// Test shader exercising the iChannel1 feedback history texture:
// exponential phosphor-style decay of the previous frame's output
// combined with the current terminal content.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord.xy / iResolution.xy;
    vec4 current = texture(iChannel0, uv);
    vec4 history = texture(iChannel1, uv);
    float dt = clamp(iTimeDelta, 0.0, 0.1);
    vec3 decayed = history.rgb * exp(-dt / 0.05);
    fragColor = vec4(max(current.rgb, decayed), current.a);
}
