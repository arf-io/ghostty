const std = @import("std");
const mtl = @import("api.zig");

/// Select the attachment format for one pipeline in the custom-shader chain.
/// User passes render to the feedback scratch texture; the final internally
/// appended present pass renders to the drawable target.
pub fn select(
    shader_index: usize,
    shader_count: usize,
    target_pixel_format: mtl.MTLPixelFormat,
    intermediate_pixel_format: mtl.MTLPixelFormat,
) mtl.MTLPixelFormat {
    std.debug.assert(shader_index < shader_count);
    return if (shader_index == shader_count - 1)
        target_pixel_format
    else
        intermediate_pixel_format;
}

test "post pipeline formats match intermediate and target attachments" {
    const target: mtl.MTLPixelFormat = .bgra8unorm;
    const intermediate: mtl.MTLPixelFormat = .rgba16float;

    try std.testing.expectEqual(
        intermediate,
        select(0, 3, target, intermediate),
    );
    try std.testing.expectEqual(
        intermediate,
        select(1, 3, target, intermediate),
    );
    try std.testing.expectEqual(
        target,
        select(2, 3, target, intermediate),
    );
}
