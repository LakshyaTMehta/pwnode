//! An audio port's stream: mono float samples in a Ring.
//!
//!   input port:  PipeWire's thread writes each cycle (`onIn`), readers take
//!   output port: a Writer writes, PipeWire's thread plays each cycle (`onOut`)
//!
//! Lives on the heap; freed by its last holder (src/life.zig).

const std = @import("std");
const Life = @import("../life.zig").Life;
const Ring = @import("Ring.zig");

const Stream = @This();

pub const Direction = enum { in, out };

pub const Options = struct {
    /// How much the ring holds; a reader this far behind starts losing samples.
    seconds: f32 = 2,
    /// Outputs: how much is kept queued for PipeWire. A Writer waits while
    /// more is queued; PipeWire's thread drops what is over 3x this.
    latency_ms: u32 = 40,
};

life: Life = .{},
gpa: std.mem.Allocator,
dir: Direction,
opts: Options,
/// The port's id in src/pw/node.c; -1 until added.
id: c_int = -1,
ring: Ring,
/// The graph's rate, as of the last cycle (0: none yet).
graph_rate: std.atomic.Value(u32) = .init(0),

// outputs: PipeWire's thread's place in the ring
play: Ring.Cursor = .{ .at = 0 },
played: std.atomic.Value(u64) = .init(0), // play.at, for the Writer
underruns: std.atomic.Value(u64) = .init(0),

pub fn create(gpa: std.mem.Allocator, dir: Direction, opts: Options) !*Stream {
    const want: usize = @intFromFloat(@ceil(opts.seconds * 48_000));
    // at least 4 graph quanta of 8192 (a write is at most a quarter)
    const len = std.math.ceilPowerOfTwoAssert(usize, @max(want, 4 * 8192));
    const buf = try gpa.alloc(f32, len);
    errdefer gpa.free(buf);
    const s = try gpa.create(Stream);
    s.* = .{ .gpa = gpa, .dir = dir, .opts = opts, .ring = .init(buf) };
    return s;
}

/// Another holder (a reader or writer).
pub fn retain(s: *Stream) void {
    s.life.retain();
}

/// Lets go; frees the stream if this was the last holder.
pub fn release(s: *Stream) void {
    if (!s.life.release()) return;
    const gpa = s.gpa;
    gpa.free(s.ring.buf);
    gpa.destroy(s);
}

/// True once the port is gone: nothing more comes or goes.
pub fn isClosed(s: *const Stream) bool {
    return s.life.isClosed();
}

/// Lost samples on an output: cycles PipeWire found nothing queued.
pub fn underrunCount(s: *const Stream) u64 {
    return s.underruns.load(.monotonic);
}

// --- PipeWire's realtime thread (src/pw/node.c callbacks) ----------------------

pub fn onIn(user: ?*anyopaque, samples: [*c]const f32, n: u32, rate: u32, nsec: u64) callconv(.c) void {
    const s: *Stream = @ptrCast(@alignCast(user));
    s.graph_rate.store(rate, .monotonic);
    s.write(samples[0..n], rate, nsec);
}

/// Appends samples (at `rate`, the first at `nsec`), whatever their length.
/// The stream's one writer: PipeWire's thread for an input, a Node.Processor
/// (also on that thread) or a Writer for an output. Never blocks or allocates.
pub fn write(s: *Stream, samples: []const f32, rate: u32, nsec: u64) void {
    var rest = samples;
    var t = nsec;
    while (rest.len > 0) {
        const k = @min(rest.len, s.ring.maxWrite());
        s.ring.write(rest[0..k], rate, t);
        if (rate > 0) t += k * std.time.ns_per_s / rate;
        rest = rest[k..];
    }
}

pub fn onOut(user: ?*anyopaque, out: [*c]f32, n: u32, rate: u32, nsec: u64) callconv(.c) void {
    _ = nsec;
    const s: *Stream = @ptrCast(@alignCast(user));
    s.graph_rate.store(rate, .monotonic);
    const target = @as(u64, s.opts.latency_ms) * rate / 1000;
    if (s.play.available(&s.ring) > 3 * target + n) s.play.keepLast(&s.ring, target + n);
    var got: usize = 0;
    while (got < n) { // twice at most: a take is thrown away only if overwritten
        const k = s.play.take(&s.ring, out[got..n]);
        if (k == 0) break;
        got += k;
    }
    if (got < n) {
        @memset(out[got..n], 0);
        if (s.ring.written.load(.monotonic) > 0) _ = s.underruns.fetchAdd(1, .monotonic);
    }
    s.played.store(s.play.at, .release);
}

test "the last holder frees (testing allocator: no leak, no double free)" {
    const s = try create(std.testing.allocator, .in, .{});
    s.retain(); // a reader
    s.release(); // the node
    try std.testing.expectEqual(1, s.life.refs.load(.monotonic));
    s.release(); // the reader: freed here
}

test "an output plays what was written, then silence" {
    const s = try create(std.testing.allocator, .out, .{});
    defer s.release();
    s.ring.write(&.{ 0.5, 0.5, 0.5 }, 48_000, 0);
    var out: [4]f32 = @splat(1);
    onOut(s, &out, 4, 48_000, 0);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0.5, 0.5, 0 }, &out);
    try std.testing.expectEqual(1, s.underrunCount());
}
