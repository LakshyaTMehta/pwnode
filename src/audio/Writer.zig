//! Writes an audio output port's stream on the app's thread, at the app's
//! rate; resampled here to the graph's (PipeWire's thread can't allocate).
//!
//!   var speaker = pw.audio.Writer.init(stream, 16_000);
//!   defer speaker.deinit(gpa);
//!   try speaker.write(io, gpa, samples);
//!
//! `write` waits while about `latency_ms` is already queued, so an app making
//! audio faster than realtime (a file) is paced by the graph. With nothing
//! playing (unlinked, graph stopped) it stops waiting and the ring overwrites.
//! It queues at most `latency_ms` more at a time, however much it is given:
//! PipeWire's thread drops what is queued beyond 3x `latency_ms` (Stream.onOut),
//! and a big write on top of a full queue went over that (a TTS app's 0.1 s
//! pieces lost all but their last few ms).

const std = @import("std");
const Stream = @import("Stream.zig");
const Resampler = @import("Resampler.zig");

const Writer = @This();

const poll_ms = 2;

stream: *Stream,
rate: u32, // the app's
resampler: Resampler = .{},
tmp: std.ArrayList(f32) = .empty,

pub fn init(stream: *Stream, rate: u32) Writer {
    std.debug.assert(stream.dir == .out);
    stream.retain();
    return .{ .stream = stream, .rate = rate };
}

pub fn deinit(w: *Writer, gpa: std.mem.Allocator) void {
    w.tmp.deinit(gpa);
    w.stream.release();
    w.* = undefined;
}

/// error.Closed: the port is gone.
pub fn write(w: *Writer, io: std.Io, gpa: std.mem.Allocator, samples: []const f32) !void {
    const s = w.stream;
    if (s.isClosed()) return error.Closed;
    const graph = blk: {
        const g = s.graph_rate.load(.monotonic);
        break :blk if (g == 0) 48_000 else g;
    };
    var data = samples;
    if (graph != w.rate) {
        if (w.resampler.rate != w.rate or w.resampler.out_rate != graph) w.resampler.reset(w.rate, graph);
        w.tmp.clearRetainingCapacity();
        try w.resampler.feed(samples, &w.tmp, gpa);
        data = w.tmp.items;
    }
    const target = @as(u64, s.opts.latency_ms) * graph / 1000;
    while (data.len > 0) {
        try w.waitForRoom(io, target, graph);
        // queued stays under 2x target: never over onOut's 3x
        const k = @min(data.len, s.ring.maxWrite(), @max(target, 1));
        s.ring.write(data[0..k], graph, 0);
        data = data[k..];
    }
}

/// Waits while more than `target` is queued, but not longer than the queue
/// takes to play: if nothing plays it, stop waiting.
fn waitForRoom(w: *Writer, io: std.Io, target: u64, graph: u32) !void {
    const s = w.stream;
    const give_up_ms = 2 * (target * 1000 / graph) + 20;
    var waited: u64 = 0;
    while (s.ring.written.load(.monotonic) -| s.played.load(.acquire) > target) {
        if (s.isClosed()) return error.Closed;
        if (waited >= give_up_ms) return;
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
        waited += poll_ms;
    }
}
