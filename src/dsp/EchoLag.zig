//! How late each mic hears the speaker, compared with the reference (what the speaker
//! played, as it reaches the node): GCC-PHAT between the reference and each mic over
//! the last 0.68 s, once a second while the reference plays; a median of confident
//! readings per mic. Positive: the mic hears it after the reference arrives (a mic
//! whose sound travels the same network path); negative: before (a mic heard at once
//! while the reference still crosses the network).
//!
//! Threads: record, due and finish on the audio thread;
//! work on the worker thread, touching only the snapshot, gcc and results, which the
//! audio thread leaves alone between due and finish.

const std = @import("std");
const gcc_mod = @import("gcc.zig");
const Gcc = gcc_mod.Gcc;
const Result = gcc_mod.Result;
const Median = @import("median.zig").Median;

pub const inputs = 8; // mics per canceller, at most
const history = 1 << 15; // 0.68 s at 48 kHz: one correlation window
const hmask = history - 1;
const interval_s = 1.0;
const min_ref_power = 1e-6; // mean square: the reference really plays (-60 dBFS)
const min_mic_power = 1e-8;
const min_conf = 10; // GCC-PHAT peak over its mean: a real echo
const max_lag_s = 0.34;

const EchoLag = @This();

rate: f32,
gcc: Gcc,
hist_ref: [history]f32 = @splat(0),
hist: [inputs][history]f32 = @splat(@splat(0)),
w: usize = 0,
since: usize = 0,
ref_power: f64 = 0, // sum of squares since the last measurement
mic_power: [inputs]f64 = @splat(0),
// the snapshot (worker's while busy) and its results
snap_ref: [history]f32 = undefined,
snap: [inputs][history]f32 = undefined,
use: [inputs]bool = @splat(false),
results: [inputs]Result = undefined,
medians: [inputs]Median = @splat(.{}),

pub fn create(gpa: std.mem.Allocator, rate: f32) !*EchoLag {
    const e = try gpa.create(EchoLag);
    errdefer gpa.destroy(e);
    e.* = .{ .rate = rate, .gcc = try Gcc.init(gpa, 2 * history) };
    return e;
}

pub fn destroy(e: *EchoLag, gpa: std.mem.Allocator) void {
    e.gcc.deinit(gpa);
    gpa.destroy(e);
}

/// This cycle's reference and mics (null: no such input). Audio thread.
pub fn record(e: *EchoLag, ref: []const f32, mics: [inputs]?[]const f32) void {
    for (ref, 0..) |x, k| {
        const at = (e.w + k) & hmask;
        e.hist_ref[at] = x;
        e.ref_power += x * x;
        for (mics, 0..) |m, i| {
            const y = if (m) |s| s[k] else 0;
            e.hist[i][at] = y;
            e.mic_power[i] += y * y;
        }
    }
    e.w = (e.w + ref.len) & hmask;
    e.since += ref.len;
}

/// A measurement is due (the reference played this past second): the snapshot is
/// taken, and true says to run `work`, then `finish`. Audio thread.
pub fn due(e: *EchoLag) bool {
    if (@as(f32, @floatFromInt(e.since)) < interval_s * e.rate) return false;
    const n: f64 = @floatFromInt(e.since);
    const playing = e.ref_power / n > min_ref_power;
    for (&e.use, e.mic_power) |*u, p| u.* = playing and p / n > min_mic_power;
    e.since = 0;
    e.ref_power = 0;
    e.mic_power = @splat(0);
    if (!playing) return false;
    for (0..history) |k| {
        const at = (e.w + k) & hmask; // oldest first
        e.snap_ref[k] = e.hist_ref[at];
        for (0..inputs) |i| e.snap[i][k] = e.hist[i][at];
    }
    return true;
}

/// The correlations. Worker thread.
pub fn work(e: *EchoLag) void {
    e.gcc.setReference(&e.snap_ref);
    const max_lag: usize = @intFromFloat(max_lag_s * e.rate);
    for (0..inputs) |i| {
        e.results[i] = if (e.use[i]) e.gcc.against(&e.snap[i], max_lag, e.rate) else .{ .lag = 0, .confidence = 0 };
    }
}

/// The work's readings into the medians. Audio thread, after `work`.
pub fn finish(e: *EchoLag) void {
    for (0..inputs) |i| {
        if (e.use[i] and e.results[i].confidence >= min_conf) e.medians[i].push(e.results[i].lag);
    }
}

/// Mic `i`'s echo lag behind the reference, in samples; null until measured.
pub fn lag(e: *const EchoLag, i: usize) ?i32 {
    return e.medians[i].value();
}

test "finds a mic hearing the reference late, and one hearing it early" {
    const gpa = std.testing.allocator;
    const e = try EchoLag.create(gpa, 48000);
    defer e.destroy(gpa);
    // noise as the reference; mic 0 hears it 480 samples later, mic 1 2400 earlier
    const n = 48000 * 4;
    const src = try gpa.alloc(f32, n + 4800);
    defer gpa.free(src);
    gcc_mod.noise(3, src);
    var mics: [inputs]?[]const f32 = @splat(null);
    var k: usize = 2400;
    while (k + 512 <= n) : (k += 512) {
        const ref = src[k..][0..512];
        mics[0] = src[k - 480 ..][0..512];
        mics[1] = src[k + 2400 ..][0..512];
        e.record(ref, mics);
        if (e.due()) {
            e.work();
            e.finish();
        }
    }
    try std.testing.expectEqual(@as(?i32, 480), e.lag(0));
    try std.testing.expectEqual(@as(?i32, -2400), e.lag(1));
}
