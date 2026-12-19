//! Reads an audio port's stream on the app's thread, in fixed chunks, at the
//! app's rate (resampled; `rate = null` keeps the graph's).
//!
//!   var mic = try pw.audio.Reader.init(stream, .{ .rate = 16_000, .chunk = 1600 });
//!   defer mic.deinit(gpa);
//!   while (try mic.next(io, gpa, &buf, 1000)) { ... }
//!
//! Holds the stream until `deinit`, so the port may be removed meanwhile:
//! `next` then hands out what is left and returns error.Closed.

const std = @import("std");
const Stream = @import("Stream.zig");
const Ring = @import("Ring.zig");
const Resampler = @import("Resampler.zig");

const Reader = @This();

pub const Options = struct {
    rate: ?u32 = null,
    chunk: u32 = 1024, // samples per `next`
};

const poll_ms = 5;

stream: *Stream,
opts: Options,
cursor: Ring.Cursor,
resampler: Resampler = .{},
ready: std.ArrayList(f32) = .empty, // resampled, not yet handed out

pub fn init(stream: *Stream, opts: Options) Reader {
    stream.retain();
    return .{ .stream = stream, .opts = opts, .cursor = stream.ring.cursor() };
}

pub fn deinit(r: *Reader, gpa: std.mem.Allocator) void {
    r.ready.deinit(gpa);
    r.stream.release();
    r.* = undefined;
}

/// Samples lost since the start: this reader fell behind the ring.
pub fn lost(r: *const Reader) u64 {
    return r.cursor.lost;
}

/// Fills `out` (opts.chunk samples): true. False after `idle_ms` with nothing
/// coming (unlinked, or the source stopped). error.Closed: the port is gone.
pub fn next(r: *Reader, io: std.Io, gpa: std.mem.Allocator, out: []f32, idle_ms: u32) !bool {
    std.debug.assert(out.len == r.opts.chunk);
    var raw: [4096]f32 = undefined;
    var waited: u32 = 0;
    while (r.ready.items.len < out.len) {
        const n = r.cursor.take(&r.stream.ring, &raw);
        if (n == 0) {
            if (r.stream.isClosed() and r.cursor.available(&r.stream.ring) == 0) return error.Closed;
            if (waited >= idle_ms) return false;
            try io.sleep(.fromMilliseconds(poll_ms), .awake);
            waited += poll_ms;
            continue;
        }
        waited = 0;
        try r.add(gpa, raw[0..n]);
    }
    @memcpy(out, r.ready.items[0..out.len]);
    const rest = r.ready.items.len - out.len;
    std.mem.copyForwards(f32, r.ready.items[0..rest], r.ready.items[out.len..]);
    r.ready.shrinkRetainingCapacity(rest);
    return true;
}

/// Doesn't wait: what came since the last call, at the graph's rate, or
/// only its newest `out.len` samples if more came (the older ones are
/// skipped, not counted as lost). For "what does it sound like now"
/// readers polling on their own clock (a level meter, tapo-kasa's strip).
/// error.Closed: the port is gone and nothing is left.
pub fn latest(r: *Reader, out: []f32) !usize {
    const ring = &r.stream.ring;
    const avail = r.cursor.available(ring);
    if (avail > out.len) r.cursor.at = ring.written.load(.acquire) - out.len;
    var n: usize = 0;
    for (0..2) |_| { // a take is thrown away only if the writer came round onto it
        n += r.cursor.take(ring, out[n..]);
        if (n == out.len or r.cursor.available(ring) == 0) break;
    }
    if (n == 0 and r.stream.isClosed()) return error.Closed;
    return n;
}

/// The graph's rate, Hz, of the samples `latest` hands out (0: none yet).
pub fn graphRate(r: *const Reader) u32 {
    return r.stream.ring.rate.load(.monotonic);
}

fn add(r: *Reader, gpa: std.mem.Allocator, samples: []const f32) !void {
    const to = r.opts.rate orelse return r.ready.appendSlice(gpa, samples);
    const from = r.stream.ring.rate.load(.monotonic);
    if (from == to) return r.ready.appendSlice(gpa, samples);
    if (from != r.resampler.rate or to != r.resampler.out_rate) r.resampler.reset(from, to);
    try r.resampler.feed(samples, &r.ready, gpa);
}

test "latest: what came, or only its newest part" {
    const gpa = std.testing.allocator;
    const s = try Stream.create(gpa, .in, .{});
    var r: Reader = .init(s, .{});
    defer r.deinit(gpa);
    s.release(); // the reader is the last holder

    var out: [4]f32 = undefined;
    try std.testing.expectEqual(0, try r.latest(&out));
    const ab = [_]f32{ 1, 2 };
    Stream.onIn(s, &ab, 2, 48_000, 0);
    try std.testing.expectEqual(2, try r.latest(&out));
    const rest = [_]f32{ 3, 4, 5, 6, 7, 8 };
    Stream.onIn(s, &rest, 6, 48_000, 0);
    try std.testing.expectEqual(4, try r.latest(&out));
    try std.testing.expectEqualSlices(f32, &.{ 5, 6, 7, 8 }, &out);
    try std.testing.expectEqual(0, r.lost());
    try std.testing.expectEqual(48_000, r.graphRate());
}

test "chunks at the app's rate; Closed once the port is gone and drained" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const s = try Stream.create(gpa, .in, .{});
    var r: Reader = .init(s, .{ .chunk = 4 });
    defer r.deinit(gpa);

    const a: [6]f32 = .{ 1, 2, 3, 4, 5, 6 };
    Stream.onIn(s, &a, 6, 48_000, 0);
    var out: [4]f32 = undefined;
    try std.testing.expect(try r.next(io, gpa, &out, 0));
    try std.testing.expectEqualSlices(f32, a[0..4], &out);
    try std.testing.expect(!try r.next(io, gpa, &out, 0)); // 2 left: not a chunk

    s.life.close(); // the node removes the port...
    s.release(); // ...and lets go: the reader still holds it
    try std.testing.expectError(error.Closed, r.next(io, gpa, &out, 0));
}
