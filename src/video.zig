//! Video input ports: raw frames, copied out of PipeWire's buffer on its
//! thread into a few slots of the port's stream (video/Ring.zig), read on
//! the app's thread:
//!
//!   const cam = try node.videoIn("input", .{});
//!   var r: pw.video.Reader = .init(cam);
//!   defer r.deinit();
//!   while (try r.latest(io, 3000)) |f| { ... f.toRgb(buf) ... }   // newest, skipping
//!   while (try r.next(io, 3000)) |f| { ... }                       // every frame, in order
//!
//! A frame stays put (its slot pinned) until the reader's next call or
//! `deinit`. Video outputs: not yet.

const std = @import("std");
const c = @import("c");
const Life = @import("life.zig").Life;
const Ring = @import("video/Ring.zig");
pub const convert = @import("video/convert.zig");

pub const Format = convert.Format;


/// A frame, as a reader gets it: valid until the reader's next call.
pub const Frame = struct {
    format: Format,
    width: u32,
    height: u32,
    t: u64, // ns, the graph's clock (CLOCK_MONOTONIC, unless a network camera drives it)
    seq: u64, // its number on the port: gaps are frames this reader didn't get
    /// The memory as it came: one block holding every plane, or a block per plane.
    blocks: [4][]const u8,
    strides: [4]u32,
    n_blocks: u8,

    /// The planes, wherever they are (`convert.split` for one block).
    pub fn planes(f: *const Frame) ?convert.Planes {
        if (f.n_blocks == 1) return convert.split(f.format, f.blocks[0], f.width, f.height, f.strides[0]);
        var p: convert.Planes = .{};
        for (0..@min(f.n_blocks, 3)) |i| {
            p.data[i] = f.blocks[i];
            p.stride[i] = f.strides[i];
        }
        return p;
    }

    /// The frame as packed RGB into `out` (width*height*3 bytes). false: it
    /// doesn't hold what its size needs.
    pub fn toRgb(f: *const Frame, out: []u8) bool {
        const p = f.planes() orelse return false;
        return convert.toRgb(f.format, p, f.width, f.height, out);
    }
};

/// A video port's stream: the ring and what holds it (src/life.zig).
pub const Stream = struct {
    pub const Direction = enum { in };
    pub const Options = struct {
        /// Frames a port keeps: the newest few, minus what readers pin.
        slots: u32 = 3,
        /// Biggest frame (bytes) a slot holds; bigger frames are dropped.
        /// Default: 1280x720 at 4 bytes a pixel (RGBx), or 1080p I420.
        max_bytes: usize = 1280 * 720 * 4,
    };

    life: Life = .{},
    gpa: std.mem.Allocator,
    dir: Direction = .in,
    /// The port's id in src/pw/node.c; -1 until added.
    id: c_int = -1,
    ring: Ring,
    buf: []u8,
    // the newest frame that came, read or not (for "is this camera fed?")
    last_t: std.atomic.Value(u64) = .init(0),
    last_size: std.atomic.Value(u64) = .init(0), // width << 32 | height

    pub fn create(gpa: std.mem.Allocator, dir: Direction, opts: Options) !*Stream {
        const n = @max(opts.slots, 1);
        const slots = try gpa.alloc(Ring.Slot, n);
        errdefer gpa.free(slots);
        const buf = try gpa.alloc(u8, n * opts.max_bytes);
        errdefer gpa.free(buf);
        const s = try gpa.create(Stream);
        s.* = .{ .gpa = gpa, .dir = dir, .ring = .init(slots, buf, opts.max_bytes), .buf = buf };
        return s;
    }

    pub fn retain(s: *Stream) void {
        s.life.retain();
    }

    /// Lets go; frees the stream if this was the last holder.
    pub fn release(s: *Stream) void {
        if (!s.life.release()) return;
        const gpa = s.gpa;
        gpa.free(s.ring.slots);
        gpa.free(s.buf);
        gpa.destroy(s);
    }

    pub fn isClosed(s: *const Stream) bool {
        return s.life.isClosed();
    }

    /// When the newest frame came (ns, CLOCK_MONOTONIC) and its size;
    /// null before the first. Any thread.
    pub fn newest(s: *const Stream) ?struct { t: u64, width: u32, height: u32 } {
        const t = s.last_t.load(.acquire);
        if (t == 0) return null;
        const size = s.last_size.load(.monotonic);
        return .{ .t = t, .width = @intCast(size >> 32), .height = @truncate(size) };
    }

    /// Frames dropped: no free slot (readers pinning them all) or too big.
    pub fn dropped(s: *const Stream) u64 {
        return s.ring.dropped.load(.monotonic);
    }

    /// PipeWire's realtime thread: a frame arrived (src/pw/video.c).
    pub fn onIn(user: ?*anyopaque, frame: [*c]const c.struct_pwn_video_frame, nsec: u64) callconv(.c) void {
        const s: *Stream = @ptrCast(@alignCast(user));
        const f = frame.*;
        var blocks: [4][]const u8 = undefined;
        const n = @min(f.blocks, 4);
        var meta: Ring.Meta = .{ .format = f.format, .width = f.width, .height = f.height, .t = nsec };
        for (0..n) |i| {
            blocks[i] = f.data[i][0..f.size[i]];
            meta.stride[i] = @intCast(@max(f.stride[i], 0));
        }
        _ = s.ring.write(meta, blocks[0..n]);
        s.last_size.store(@as(u64, f.width) << 32 | f.height, .monotonic);
        // our clock, not the frame's: a network camera's graph runs on its own
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        const now: u64 = @intCast(@as(i128, ts.sec) * std.time.ns_per_s + ts.nsec);
        s.last_t.store(@max(now, 1), .release);
    }
};

/// Reads a video input's frames on the app's thread. Holds the stream until
/// `deinit`, so the port may be removed meanwhile (then error.Closed).
pub const Reader = struct {
    const poll_ms = 2;
    const Which = Ring.Which;

    stream: *Stream,
    seen: u64 = 0, // the last frame number handed out
    held: ?*Ring.Slot = null,

    pub fn init(stream: *Stream) Reader {
        stream.retain();
        return .{ .stream = stream, .seen = stream.ring.written.load(.acquire) };
    }

    pub fn deinit(r: *Reader) void {
        r.drop();
        r.stream.release();
        r.* = undefined;
    }

    /// The next frame in order (the oldest one kept, if this reader fell
    /// behind); null after `timeout_ms` with none. error.Closed: the port is gone.
    pub fn next(r: *Reader, io: std.Io, timeout_ms: u32) !?Frame {
        return r.wait(io, timeout_ms, .oldest);
    }

    /// The newest frame not yet handed out, skipping older ones.
    pub fn latest(r: *Reader, io: std.Io, timeout_ms: u32) !?Frame {
        return r.wait(io, timeout_ms, .newest);
    }

    fn wait(r: *Reader, io: std.Io, timeout_ms: u32, which: Which) !?Frame {
        r.drop();
        var waited: u32 = 0;
        while (true) {
            if (r.stream.ring.pin(r.seen, which)) |s| {
                r.held = s;
                r.seen = s.seq.load(.acquire);
                return frameOf(s);
            }
            if (r.stream.isClosed()) return error.Closed;
            if (waited >= timeout_ms) return null;
            try io.sleep(.fromMilliseconds(poll_ms), .awake);
            waited += poll_ms;
        }
    }

    fn drop(r: *Reader) void {
        if (r.held) |s| Ring.unpin(s);
        r.held = null;
    }

    fn frameOf(s: *const Ring.Slot) Frame {
        const m = s.meta;
        var f: Frame = .{
            .format = std.enums.fromInt(Format, m.format) orelse .unknown,
            .width = m.width,
            .height = m.height,
            .t = m.t,
            .seq = s.seq.load(.monotonic),
            .blocks = @splat(&.{}),
            .strides = m.stride,
            .n_blocks = m.blocks,
        };
        for (0..m.blocks) |i| f.blocks[i] = s.data[m.offset[i]..][0..m.size[i]];
        return f;
    }
};

test "a reader gets frames in order, or only the newest" {
    const s = try Stream.create(std.testing.allocator, .in, .{ .slots = 3, .max_bytes = 16 });
    defer s.release();
    var r: Reader = .init(s);
    defer r.deinit();
    const io = std.testing.io;
    try std.testing.expectEqual(null, try r.next(io, 0));
    const y: [4]u8 = @splat(128);
    const uv: [2]u8 = @splat(128);
    for (0..3) |_| {
        var f: c.struct_pwn_video_frame = std.mem.zeroes(c.struct_pwn_video_frame);
        f.format = @intFromEnum(Format.i420);
        f.width = 2;
        f.height = 2;
        f.blocks = 1;
        var block = y ++ uv;
        f.data[0] = &block;
        f.size[0] = block.len;
        Stream.onIn(s, &f, 7);
    }
    const first = (try r.next(io, 0)).?;
    try std.testing.expectEqual(1, first.seq);
    var rgb: [12]u8 = undefined;
    try std.testing.expect(first.toRgb(&rgb));
    try std.testing.expectEqual(128, rgb[0]);
    const newest = (try r.latest(io, 0)).?;
    try std.testing.expectEqual(3, newest.seq); // 2 skipped
    try std.testing.expectEqual(null, try r.latest(io, 0));
}
