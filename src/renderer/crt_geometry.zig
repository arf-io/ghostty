//! Pointer warping for the CRT display shader.
//!
//! The CRT simulation is a post-process: it resamples the terminal image
//! through a virtual tube's geometry, so what you see at a given screen
//! pixel is not the cell the terminal thinks lives there. On a curved tube
//! the error is worst in the corners, where selecting text or hitting a
//! mouse-reporting target becomes guesswork.
//!
//! The shader's `warpToContent()` maps a screen position to the content
//! position it samples. That is exactly the direction a pointer needs: the
//! pixel under the cursor is *displaying* content `warpToContent(cursor)`,
//! so applying the same function to the pointer lands it on the cell the
//! user is actually looking at. No inverse is required.
//!
//! Only the steady-state terms are ported. The shader's warp also carries
//! transient factors -- power-on span collapse, sync-settle skew, degauss
//! shimmy, and HV breathing that tracks average picture level -- which are
//! animated and, for a settled tube, unity. Reproducing them would make the
//! pointer chase the picture. They are deliberately omitted; see
//! `warpToContent` for the per-term accounting.
//!
//! Values are parsed out of the generated shader source rather than
//! configured separately, so the mapping tracks whatever preset is live:
//! `crtctl` regenerates the shader and reloads the config on every knob
//! turn, and this is re-derived from the same file the GPU just got.

const std = @import("std");
const Allocator = std.mem.Allocator;
const configpkg = @import("../config.zig");

const log = std.log.scoped(.crt_geometry);

/// Largest shader we'll read looking for the define block. The generated
/// passes are ~60KB; this is slack, not a target.
const max_shader_bytes = 4 * 1024 * 1024;

/// Derive the tube geometry from a `custom-shader` path list.
///
/// Shaders are read in configured order and the last one carrying a `CRT_*`
/// define block wins, which is the optical pass: the generator emits the
/// same geometry into every pass, and the display pass is the one that
/// actually resamples through it.
///
/// This never fails the caller. A shader that cannot be read or parsed is
/// logged and skipped, leaving the pointer unwarped -- degrading to today's
/// behavior is always better than moving the pointer somewhere wrong.
pub fn fromShaderPaths(
    alloc: Allocator,
    paths: configpkg.RepeatablePath,
) Geometry {
    var result: Geometry = .identity;

    for (paths.value.items) |item| {
        const path, const optional = switch (item) {
            .optional => |p| .{ p, true },
            .required => |p| .{ p, false },
        };

        const src = std.fs.cwd().readFileAlloc(
            alloc,
            path,
            max_shader_bytes,
        ) catch |err| {
            if (err != error.FileNotFound or !optional) {
                log.warn(
                    "unable to read shader for pointer warp, " ++
                        "pointer will not be warped path={s} err={}",
                    .{ path, err },
                );
            }
            continue;
        };
        defer alloc.free(src);

        const parsed = Geometry.parse(src);
        if (!parsed.isIdentity()) result = parsed;
    }

    return result;
}

/// The steady-state geometry of the virtual tube, as parsed from the
/// `#define CRT_*` block that the generator injects into each shader.
///
/// Defaults are the neutral element: a flat tube at unity size and centered,
/// which makes `warpToContent` the identity map. A shader with none of these
/// defines (any ordinary Shadertoy shader) therefore leaves the pointer
/// untouched.
pub const Geometry = struct {
    /// 0 = flat, 1 = cylindrical (horizontal only -- an aperture grille
    /// cannot curve vertically), 2 = spherical.
    geom_mode: u8 = 0,
    /// Faceplate curvature, in the shader's arbitrary radius units. Larger
    /// is flatter; the shader clamps to >= 1.
    curve_radius: f64 = 8.0,
    /// E-W correction misadjust: vertical-rate parabola modulating width.
    pincushion: f64 = 0.0,
    /// Yoke asymmetry.
    trapezoid: f64 = 0.0,
    parallelogram: f64 = 0.0,
    /// Yoke rotation, radians.
    rotation: f64 = 0.0,
    /// Service-pot size and position.
    h_size: f64 = 1.0,
    v_size: f64 = 1.0,
    h_pos: f64 = 0.0,
    v_pos: f64 = 0.0,
    /// Fraction of the image scanned off the edges of the faceplate.
    overscan: f64 = 0.0,

    pub const identity: Geometry = .{};

    /// True when this geometry maps every point to itself, so callers can
    /// skip the work entirely.
    pub fn isIdentity(self: Geometry) bool {
        return self.geom_mode == 0 and
            self.pincushion == 0.0 and
            self.trapezoid == 0.0 and
            self.parallelogram == 0.0 and
            self.rotation == 0.0 and
            self.h_size == 1.0 and
            self.v_size == 1.0 and
            self.h_pos == 0.0 and
            self.v_pos == 0.0 and
            self.overscan == 0.0;
    }

    /// Parse the `#define CRT_*` block out of shader source.
    ///
    /// Unrecognized defines are ignored and a shader with none of them
    /// yields `identity`, so this is safe to run over any custom shader.
    pub fn parse(src: []const u8) Geometry {
        var self: Geometry = .{};
        var found = false;

        var lines = std.mem.tokenizeAny(u8, src, "\r\n");
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (!std.mem.startsWith(u8, line, "#define ")) continue;

            var it = std.mem.tokenizeAny(u8, line["#define ".len..], " \t");
            const name = it.next() orelse continue;
            if (!std.mem.startsWith(u8, name, "CRT_")) continue;
            const value = it.next() orelse continue;

            if (setField(&self, name, value)) found = true;
        }

        if (!found) return .identity;
        return self;
    }

    fn setField(self: *Geometry, name: []const u8, value: []const u8) bool {
        // The generator emits ints for enum/int params and a decimal float
        // for everything else, but parse defensively either way: a value
        // we can't read leaves the neutral default rather than a garbage
        // warp that would move the pointer somewhere arbitrary.
        if (std.mem.eql(u8, name, "CRT_GEOM_MODE")) {
            self.geom_mode = std.fmt.parseInt(u8, value, 10) catch return false;
            return true;
        }

        const target: *f64 =
            if (std.mem.eql(u8, name, "CRT_CURVE_RADIUS")) &self.curve_radius
            else if (std.mem.eql(u8, name, "CRT_PINCUSHION")) &self.pincushion
            else if (std.mem.eql(u8, name, "CRT_TRAPEZOID")) &self.trapezoid
            else if (std.mem.eql(u8, name, "CRT_PARALLELOGRAM")) &self.parallelogram
            else if (std.mem.eql(u8, name, "CRT_ROTATION")) &self.rotation
            else if (std.mem.eql(u8, name, "CRT_H_SIZE")) &self.h_size
            else if (std.mem.eql(u8, name, "CRT_V_SIZE")) &self.v_size
            else if (std.mem.eql(u8, name, "CRT_H_POS")) &self.h_pos
            else if (std.mem.eql(u8, name, "CRT_V_POS")) &self.v_pos
            else if (std.mem.eql(u8, name, "CRT_OVERSCAN")) &self.overscan
            else return false;

        target.* = std.fmt.parseFloat(f64, value) catch return false;
        return true;
    }

    /// Map a screen position to the content position displayed there.
    ///
    /// `p` is normalized device coordinates: [-1, 1] on both axes, y up,
    /// matching the shader's `fragCoord / res * 2.0 - 1.0`. The result is a
    /// content uv in [0, 1], y up, matching the shader's sampling space.
    /// Both may fall outside their nominal range -- a point on the bezel
    /// has no content under it -- and callers decide what that means.
    ///
    /// This is a term-for-term port of `warpToContent()` in
    /// `crt-display.glsl.tmpl`. The transient factors are pinned to their
    /// settled values: `env.skew` = 0 (sync has locked), `env.hSpan`,
    /// `env.vSpan` and `env.sizeMul` = 1 (the raster has finished opening),
    /// `dgWobble` = 0 (no degauss in flight), and `apl` = 0 so HV breathing
    /// contributes nothing. A pointer that breathed with picture brightness
    /// would be worse than one that ignores it.
    pub fn warpToContent(self: Geometry, p_in: [2]f64) [2]f64 {
        var p = p_in;

        // Raster rotation (yoke rotation).
        //
        // Both components read both of the *pre-rotation* coordinates, so
        // they must be read out before either is written. Assigning a
        // struct literal straight back into `p` does not do that: result
        // location semantics build the literal in place, so the second
        // component would see an already-rotated p[0].
        if (self.rotation != 0.0) {
            const rc = @cos(self.rotation);
            const rs = @sin(self.rotation);
            const px = p[0];
            const py = p[1];
            // GLSL fills a mat2 column by column, so the shader's
            // `mat2(rc, -rs, rs, rc) * p` is this, not its transpose.
            p[0] = rc * px + rs * py;
            p[1] = rc * py - rs * px;
        }

        // Parallelogram + trapezoid (yoke asymmetry).
        p[0] += self.parallelogram * p[1];
        p[0] *= 1.0 + self.trapezoid * p[1];

        // Faceplate curvature (Lottes form). Cylindrical bends the
        // horizontal only; spherical bends both, and both factors come off
        // the *pre-warp* p exactly as the GLSL vector expression does.
        if (self.geom_mode != 0) {
            const w = 1.0 / @max(self.curve_radius, 1.0);
            const wx = 0.18 * w;
            const wy = 0.24 * w;
            if (self.geom_mode == 1) {
                p[0] *= 1.0 + wx * p[1] * p[1];
            } else {
                // Same hazard as the rotation above: the GLSL is a single
                // vector expression, so both factors come off the
                // pre-warp p. Bind them before writing either component.
                const fx = 1.0 + wx * p[1] * p[1];
                const fy = 1.0 + wy * p[0] * p[0];
                p[0] *= fx;
                p[1] *= fy;
            }
        }

        // Pincushion residual.
        p[0] *= 1.0 + self.pincushion * (p[1] * p[1] - 0.5) * 2.0;

        // Size / position / overscan.
        const span: [2]f64 = .{
            @max(self.h_size * (1.0 + self.overscan), 1e-4),
            @max(self.v_size * (1.0 + self.overscan), 1e-4),
        };
        p[0] /= span[0];
        p[1] /= span[1];
        p[0] -= self.h_pos * 2.0;
        p[1] -= self.v_pos * 2.0;

        return .{ p[0] * 0.5 + 0.5, p[1] * 0.5 + 0.5 };
    }

    /// Map a pointer position in surface pixels to the surface pixel whose
    /// content the user is pointing at.
    ///
    /// Input and output are both y-down from the top-left, which is what
    /// the windowing system reports and what the grid conversion expects;
    /// the y flips into and out of the shader's y-up space happen here.
    ///
    /// The result is clamped to the surface. A click on the bezel -- past
    /// the edge of the picture, which a curved tube always has -- resolves
    /// to the nearest real cell instead of wrapping to the far side.
    pub fn mapSurfacePos(
        self: Geometry,
        xpos: f64,
        ypos: f64,
        width: f64,
        height: f64,
    ) struct { x: f64, y: f64 } {
        if (self.isIdentity() or width <= 0 or height <= 0) {
            return .{ .x = xpos, .y = ypos };
        }

        // Surface pixels (y down) -> NDC (y up).
        const p: [2]f64 = .{
            (xpos / width) * 2.0 - 1.0,
            1.0 - (ypos / height) * 2.0,
        };

        const uv = self.warpToContent(p);

        // Content uv (y up) -> surface pixels (y down).
        return .{
            .x = std.math.clamp(uv[0] * width, 0.0, width),
            .y = std.math.clamp((1.0 - uv[1]) * height, 0.0, height),
        };
    }
};

test "identity geometry leaves positions untouched" {
    const g: Geometry = .identity;
    try std.testing.expect(g.isIdentity());

    const r = g.mapSurfacePos(123.0, 456.0, 1920.0, 1080.0);
    try std.testing.expectEqual(@as(f64, 123.0), r.x);
    try std.testing.expectEqual(@as(f64, 456.0), r.y);
}

test "a shader with no CRT defines parses as identity" {
    const src =
        \\#version 430 core
        \\#define SOME_OTHER_THING 3
        \\void mainImage(out vec4 c, in vec2 f) { c = vec4(1.0); }
    ;
    try std.testing.expect(Geometry.parse(src).isIdentity());
}

test "parse reads the generated define block" {
    const src =
        \\#define CRT_GEOM_MODE 2
        \\#define CRT_CURVE_RADIUS 3.5
        \\#define CRT_H_SIZE 1.0
        \\#define CRT_V_SIZE 1.0
        \\#define CRT_H_POS 0.0
        \\#define CRT_V_POS 0.0
        \\#define CRT_PINCUSHION 0.0
        \\#define CRT_TRAPEZOID 0.0
        \\#define CRT_PARALLELOGRAM 0.0
        \\#define CRT_ROTATION 0.0
        \\#define CRT_OVERSCAN 0.0
    ;
    const g = Geometry.parse(src);
    try std.testing.expectEqual(@as(u8, 2), g.geom_mode);
    try std.testing.expectEqual(@as(f64, 3.5), g.curve_radius);
    try std.testing.expect(!g.isIdentity());
}

test "the center of the screen is always the center of the content" {
    // Every term in the warp is either odd or even about the origin, so a
    // centered, symmetric tube must leave the exact center fixed. If this
    // fails the mapping has picked up an offset and everything else is
    // suspect.
    const g: Geometry = .{ .geom_mode = 2, .curve_radius = 3.5 };
    const uv = g.warpToContent(.{ 0.0, 0.0 });
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), uv[0], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), uv[1], 1e-12);
}

test "curvature pushes corners outward, which is what makes them hard to hit" {
    // A spherical tube magnifies toward the center: the content sampled at
    // a corner pixel lies *beyond* the content corner. That is precisely
    // the error the user feels -- the cell they want has been pulled away
    // from where it is drawn -- so assert its direction, not just that
    // something changed.
    const g: Geometry = .{ .geom_mode = 2, .curve_radius = 3.5 };

    const uv = g.warpToContent(.{ 1.0, 1.0 }); // top-right corner
    try std.testing.expect(uv[0] > 1.0);
    try std.testing.expect(uv[1] > 1.0);

    // ... and the effect is symmetric about the origin.
    const uv2 = g.warpToContent(.{ -1.0, -1.0 });
    try std.testing.expectApproxEqAbs(1.0 - uv[0], uv2[0], 1e-12);
    try std.testing.expectApproxEqAbs(1.0 - uv[1], uv2[1], 1e-12);
}

test "a flatter tube warps less than a curved one" {
    const curved: Geometry = .{ .geom_mode = 2, .curve_radius = 3.5 };
    const flatter: Geometry = .{ .geom_mode = 2, .curve_radius = 12.0 };

    const a = curved.warpToContent(.{ 0.8, 0.8 });
    const b = flatter.warpToContent(.{ 0.8, 0.8 });
    try std.testing.expect(a[0] > b[0]);
    try std.testing.expect(a[1] > b[1]);
}

test "cylindrical bends horizontally only" {
    // A Trinitron's grille cannot curve vertically, so the vertical axis
    // must come through untouched.
    const g: Geometry = .{ .geom_mode = 1, .curve_radius = 3.5 };
    const uv = g.warpToContent(.{ 0.7, 0.7 });
    try std.testing.expect(uv[0] > 0.85);
    try std.testing.expectApproxEqAbs(@as(f64, 0.85), uv[1], 1e-12);
}

test "mapSurfacePos keeps the pointer on the surface" {
    const g: Geometry = .{ .geom_mode = 2, .curve_radius = 3.5 };
    const w: f64 = 1920.0;
    const h: f64 = 1080.0;

    // Corners map outside the content and must clamp, not wrap.
    for ([_][2]f64{ .{ 0, 0 }, .{ w, 0 }, .{ 0, h }, .{ w, h } }) |c| {
        const r = g.mapSurfacePos(c[0], c[1], w, h);
        try std.testing.expect(r.x >= 0.0 and r.x <= w);
        try std.testing.expect(r.y >= 0.0 and r.y <= h);
    }

    // The center stays put under the y flips.
    const mid = g.mapSurfacePos(w / 2.0, h / 2.0, w, h);
    try std.testing.expectApproxEqAbs(w / 2.0, mid.x, 1e-9);
    try std.testing.expectApproxEqAbs(h / 2.0, mid.y, 1e-9);
}

test "overscan and size move the pointer the same way they move the picture" {
    // Overscan scans the image off the edges: the content under a given
    // pixel is further out than it would otherwise be.
    const plain: Geometry = .{ .h_size = 1.0 };
    const over: Geometry = .{ .overscan = 0.1 };
    try std.testing.expect(!over.isIdentity());

    const a = plain.warpToContent(.{ 0.5, 0.0 });
    const b = over.warpToContent(.{ 0.5, 0.0 });
    try std.testing.expect(b[0] < a[0]);
}

test "rotation reads both axes before writing either" {
    // Regression: writing the rotated pair back as a struct literal builds
    // it in place, so the y term reads an already-rotated x and comes out
    // scaled by an extra cos(theta). Rotating a point on the +x axis is the
    // cheapest case that exposes it -- the answer is exactly
    // (cos t, -sin t) * r, with no cross-contamination. The sign matches the
    // shader, whose mat2 is column-major.
    const t: f64 = 0.05;
    const r: f64 = 0.2;
    const g: Geometry = .{ .rotation = t };

    // Undo the final *0.5+0.5 to compare against the raw rotation.
    const uv = g.warpToContent(.{ r, 0.0 });
    const x = (uv[0] - 0.5) * 2.0;
    const y = (uv[1] - 0.5) * 2.0;

    try std.testing.expectApproxEqAbs(@cos(t) * r, x, 1e-12);
    try std.testing.expectApproxEqAbs(-@sin(t) * r, y, 1e-12);
}

test "rotation preserves length" {
    // A rotation is rigid. With every other term neutral, the distance from
    // the origin must survive it -- another way the in-place-write bug shows
    // up, since the bad y term shortens the vector.
    const g: Geometry = .{ .rotation = 0.37 };
    const p: [2]f64 = .{ 0.6, -0.25 };

    const uv = g.warpToContent(p);
    const x = (uv[0] - 0.5) * 2.0;
    const y = (uv[1] - 0.5) * 2.0;

    try std.testing.expectApproxEqAbs(
        @sqrt(p[0] * p[0] + p[1] * p[1]),
        @sqrt(x * x + y * y),
        1e-12,
    );
}

test "y flip is not doubled" {
    // A point in the top half of the surface must stay in the top half.
    // Getting this wrong is silent and total, so pin it.
    const g: Geometry = .{ .geom_mode = 2, .curve_radius = 3.5 };
    const r = g.mapSurfacePos(960.0, 100.0, 1920.0, 1080.0);
    try std.testing.expect(r.y < 540.0);
}
