//! Raw video frames to packed 8-bit RGB. YUV as full-range BT.601, which is
//! what webcams and decoders give. (From watcher's src/video/convert.zig.)
//!
//! A frame comes as planes (Y, then U and V, or UV interleaved for NV12),
//! each with its own stride: in one memory block (a v4l2 camera; `split`
//! finds the planes) or a block per plane (a GStreamer feeder).

const std = @import("std");

/// node.h's enum pwn_video_format.
pub const Format = enum(c_int) { unknown = 0, i420, nv12, yuy2, uyvy, rgb, bgrx, rgbx };

pub const Planes = struct {
    data: [3][]const u8 = .{ &.{}, &.{}, &.{} },
    stride: [3]usize = .{ 0, 0, 0 },
};

/// Bytes per pixel of a packed format's single plane.
fn packed_bpp(format: Format) usize {
    return switch (format) {
        .yuy2, .uyvy => 2,
        .rgb => 3,
        .bgrx, .rgbx => 4,
        else => 0,
    };
}

/// The planes of a frame that is one block (stride: of the first plane;
/// 0 = packed). null: too short.
pub fn split(format: Format, block: []const u8, w: usize, h: usize, stride_in: usize) ?Planes {
    const ch = (h + 1) / 2;
    var p: Planes = .{};
    switch (format) {
        .i420 => {
            const s = if (stride_in == 0) w else stride_in;
            const cs = (s + 1) / 2;
            if (block.len < s * h + 2 * cs * ch) return null;
            p.data = .{ block[0 .. s * h], block[s * h ..][0 .. cs * ch], block[s * h + cs * ch ..][0 .. cs * ch] };
            p.stride = .{ s, cs, cs };
        },
        .nv12 => {
            const s = if (stride_in == 0) w else stride_in;
            if (block.len < s * h + s * ch) return null;
            p.data[0] = block[0 .. s * h];
            p.data[1] = block[s * h ..][0 .. s * ch];
            p.stride = .{ s, s, 0 };
        },
        .yuy2, .uyvy, .rgb, .bgrx, .rgbx => {
            const s = if (stride_in != 0) stride_in else w * packed_bpp(format);
            if (block.len < s * h) return null;
            p.data[0] = block[0 .. s * h];
            p.stride[0] = s;
        },
        .unknown => return null,
    }
    return p;
}

/// Converts a `w`x`h` frame into `out` (w*h*3 bytes). false: the planes
/// are too short for the size, or the format unknown.
pub fn toRgb(format: Format, p: Planes, w: usize, h: usize, out: []u8) bool {
    std.debug.assert(out.len >= w * h * 3);
    if (!fits(format, p, w, h)) return false;
    switch (format) {
        .i420 => for (0..h) |y| for (0..w) |x| {
            const c = (y / 2) * p.stride[1] + x / 2;
            put(out, y * w + x, p.data[0][y * p.stride[0] + x], p.data[1][c], p.data[2][(y / 2) * p.stride[2] + x / 2]);
        },
        .nv12 => for (0..h) |y| for (0..w) |x| {
            const c = (y / 2) * p.stride[1] + (x / 2) * 2;
            put(out, y * w + x, p.data[0][y * p.stride[0] + x], p.data[1][c], p.data[1][c + 1]);
        },
        .yuy2 => for (0..h) |y| for (0..w) |x| {
            const pair = y * p.stride[0] + (x / 2) * 4; // Y0 U Y1 V
            put(out, y * w + x, p.data[0][pair + (x % 2) * 2], p.data[0][pair + 1], p.data[0][pair + 3]);
        },
        .uyvy => for (0..h) |y| for (0..w) |x| {
            const pair = y * p.stride[0] + (x / 2) * 4; // U Y0 V Y1
            put(out, y * w + x, p.data[0][pair + 1 + (x % 2) * 2], p.data[0][pair], p.data[0][pair + 2]);
        },
        .rgb => for (0..h) |y| @memcpy(out[y * w * 3 ..][0 .. w * 3], p.data[0][y * p.stride[0] ..][0 .. w * 3]),
        .rgbx, .bgrx => for (0..h) |y| for (0..w) |x| {
            const px = p.data[0][y * p.stride[0] + x * 4 ..][0..4];
            const o = out[(y * w + x) * 3 ..][0..3];
            o.* = if (format == .rgbx) .{ px[0], px[1], px[2] } else .{ px[2], px[1], px[0] };
        },
        .unknown => return false,
    }
    return true;
}

/// Whether every plane holds what `w`x`h` needs.
fn fits(format: Format, p: Planes, w: usize, h: usize) bool {
    if (w == 0 or h == 0) return false;
    const cw = (w + 1) / 2;
    const ch = (h + 1) / 2;
    const need = struct {
        fn f(data: []const u8, stride: usize, rows: usize, row: usize) bool {
            return stride >= row and data.len >= stride * (rows - 1) + row;
        }
    }.f;
    return switch (format) {
        .i420 => need(p.data[0], p.stride[0], h, w) and need(p.data[1], p.stride[1], ch, cw) and need(p.data[2], p.stride[2], ch, cw),
        .nv12 => need(p.data[0], p.stride[0], h, w) and need(p.data[1], p.stride[1], ch, cw * 2),
        .yuy2, .uyvy => need(p.data[0], p.stride[0], h, cw * 4),
        .rgb => need(p.data[0], p.stride[0], h, w * 3),
        .bgrx, .rgbx => need(p.data[0], p.stride[0], h, w * 4),
        .unknown => false,
    };
}

fn put(out: []u8, pixel: usize, y: u8, u: u8, v: u8) void {
    const fy: f32 = @floatFromInt(y);
    const fu = @as(f32, @floatFromInt(u)) - 128;
    const fv = @as(f32, @floatFromInt(v)) - 128;
    out[pixel * 3 + 0] = clamp(fy + 1.402 * fv);
    out[pixel * 3 + 1] = clamp(fy - 0.344 * fu - 0.714 * fv);
    out[pixel * 3 + 2] = clamp(fy + 1.772 * fu);
}

fn clamp(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v + 0.5, 0, 255));
}

test "grey stays grey; red in one I420 block and in three" {
    var out: [12]u8 = undefined;
    // 2x2 I420 in one block: Y 4, U 1, V 1
    try std.testing.expect(toRgb(.i420, split(.i420, &.{ 128, 128, 128, 128, 128, 128 }, 2, 2, 0).?, 2, 2, &out));
    const grey: [12]u8 = @splat(128);
    try std.testing.expectEqualSlices(u8, &grey, &out);
    // red: Y 76, U 85, V 255, as a feeder sends it (a block per plane)
    const planes: Planes = .{ .data = .{ &.{ 76, 76, 76, 76 }, &.{85}, &.{255} }, .stride = .{ 2, 1, 1 } };
    try std.testing.expect(toRgb(.i420, planes, 2, 2, &out));
    try std.testing.expect(out[0] > 240 and out[1] < 15 and out[2] < 15);
    // too short
    try std.testing.expectEqual(null, split(.i420, &.{ 1, 2, 3 }, 2, 2, 0));
}

test "packed formats: YUY2 and UYVY agree, BGRx swaps to RGB" {
    var a: [6]u8 = undefined;
    var b: [6]u8 = undefined;
    // 2x1, red-ish: Y 76 76, U 85, V 255
    try std.testing.expect(toRgb(.yuy2, split(.yuy2, &.{ 76, 85, 76, 255 }, 2, 1, 0).?, 2, 1, &a));
    try std.testing.expect(toRgb(.uyvy, split(.uyvy, &.{ 85, 76, 255, 76 }, 2, 1, 0).?, 2, 1, &b));
    try std.testing.expectEqualSlices(u8, &a, &b);
    var c: [3]u8 = undefined;
    try std.testing.expect(toRgb(.bgrx, split(.bgrx, &.{ 3, 2, 1, 0 }, 1, 1, 0).?, 1, 1, &c));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &c);
    try std.testing.expect(!toRgb(.rgbx, .{}, 0, 0, &c)); // nothing to convert
}
