//! Video: raw frames. A slot owns its memory, since PipeWire's buffer is
//! only valid inside the graph cycle: an input copies the frame in, an
//! output copies the app's frame out.

const std = @import("std");
const Time = @import("root.zig").Time;
const StreamOf = @import("stream.zig").Stream;

pub const Format = enum { i420, nv12, yuy2, uyvy, rgb, bgrx, rgbx };

pub const Plane = struct {
    offset: u32 = 0, // into Frame.data
    size: u32 = 0,
    stride: u32 = 0, // bytes per row
};

pub const Frame = struct {
    t: Time = 0,
    format: Format = .i420,
    width: u32 = 0,
    height: u32 = 0,
    n_planes: u8 = 0,
    planes: [4]Plane = @splat(.{}),
    data: []u8 = &.{}, // the slot's memory; capacity = Config.max_bytes

    pub const Config = struct {
        /// Biggest frame a slot holds (default: 1920x1080 RGBx).
        max_bytes: usize = 1920 * 1080 * 4,
    };
    pub fn initSlot(gpa: std.mem.Allocator, cfg: Config) !Frame {
        return .{ .data = try gpa.alloc(u8, cfg.max_bytes) };
    }
    pub fn deinitSlot(f: *Frame, gpa: std.mem.Allocator) void {
        gpa.free(f.data);
    }
    pub fn copy(dst: *Frame, src: *const Frame) void {
        _ = dst;
        _ = src;
        @panic("TODO"); // copies the planes' bytes; drops a frame bigger than the slot
    }

    pub fn plane(f: *const Frame, i: u8) []const u8 {
        const p = f.planes[i];
        return f.data[p.offset..][0..p.size];
    }
};

pub const Stream = StreamOf(Frame);

/// An output port's format, fixed when the node starts. Changing the size
/// later renegotiates the format (TODO: `Node.setVideoFormat`).
pub const OutFormat = struct {
    format: Format,
    width: u32,
    height: u32,
    fps: u32,
};
