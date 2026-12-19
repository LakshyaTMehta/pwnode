//! Any rate to any rate (from commander, where the output was fixed at
//! 16 kHz): each output sample is a windowed-sinc (Blackman) sum over the
//! input around its position, with the cutoff below the lower Nyquist
//! frequency so nothing folds back. Plain and slow by DSP standards, but
//! fine for a few ports at speech or music rates.

const std = @import("std");

const half = 16; // taps each side, in output samples' worth of input
const keep = 4096; // input samples held (more than the taps ever need)

const Resampler = @This();

rate: u32 = 0, // input rate (0: not started)
out_rate: u32 = 0,
step: f64 = 1, // input samples per output sample
cutoff: f64 = 0.5, // in cycles per input sample
reach: usize = half, // taps each side, in input samples
buf: [keep]f32 = undefined,
len: usize = 0, // samples in buf
pos: f64 = 0, // where in buf the next output sample sits

/// Starts over, from `rate` to `out_rate` (also when either changes).
pub fn reset(r: *Resampler, rate: u32, out_rate: u32) void {
    r.rate = rate;
    r.out_rate = out_rate;
    r.step = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(out_rate));
    r.cutoff = 0.45 / @max(r.step, 1); // just below the lower Nyquist
    r.reach = @intFromFloat(@ceil(half * @max(r.step, 1)));
    r.len = 0;
    r.pos = @floatFromInt(r.reach); // the first output needs `reach` samples before it
    @memset(r.buf[0..r.reach], 0);
    r.len = r.reach;
}

/// Feeds `in` (at the current rate); appends what it makes to `out`.
pub fn feed(r: *Resampler, in: []const f32, out: *std.ArrayList(f32), gpa: std.mem.Allocator) !void {
    var rest = in;
    while (rest.len > 0) {
        const n = @min(rest.len, keep - r.len);
        @memcpy(r.buf[r.len..][0..n], rest[0..n]);
        r.len += n;
        rest = rest[n..];
        while (r.pos + @as(f64, @floatFromInt(r.reach)) < @as(f64, @floatFromInt(r.len))) {
            try out.append(gpa, r.at(r.pos));
            r.pos += r.step;
        }
        // drop what no later output reaches
        const first: usize = @intFromFloat(@max(@floor(r.pos) - @as(f64, @floatFromInt(r.reach)), 0));
        std.mem.copyForwards(f32, r.buf[0 .. r.len - first], r.buf[first..r.len]);
        r.len -= first;
        r.pos -= @floatFromInt(first);
    }
}

fn at(r: *Resampler, pos: f64) f32 {
    const center: isize = @intFromFloat(@floor(pos));
    const reach: isize = @intCast(r.reach);
    var sum: f64 = 0;
    var k = center - reach + 1;
    while (k <= center + reach) : (k += 1) {
        const d = pos - @as(f64, @floatFromInt(k)); // distance in input samples
        sum += r.buf[@intCast(k)] * tap(d, r.cutoff, @floatFromInt(r.reach));
    }
    return @floatCast(sum);
}

/// The low-pass's weight `d` samples away: 2fc sinc(2fc d), Blackman-windowed over ±reach.
fn tap(d: f64, fc: f64, reach: f64) f64 {
    const x = 2 * fc * d;
    const sinc = if (@abs(x) < 1e-9) 1 else @sin(std.math.pi * x) / (std.math.pi * x);
    const w = (d / reach + 1) / 2; // 0..1 across the window
    if (w <= 0 or w >= 1) return 0;
    const blackman = 0.42 - 0.5 * @cos(2 * std.math.pi * w) + 0.08 * @cos(4 * std.math.pi * w);
    return 2 * fc * sinc * blackman;
}

/// A sine of `hz` at `rate`, resampled: its RMS (after the start-up).
fn sineThrough(rate: u32, hz: f64) !f64 {
    const gpa = std.testing.allocator;
    var r: Resampler = .{};
    r.reset(rate, 16_000);
    var out: std.ArrayList(f32) = .empty;
    defer out.deinit(gpa);
    var block: [480]f32 = undefined;
    var n: usize = 0;
    for (0..200) |_| { // a second or so, in blocks like PipeWire's
        for (&block) |*s| {
            s.* = @floatCast(@sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(rate))));
            n += 1;
        }
        try r.feed(&block, &out, gpa);
    }
    var sum: f64 = 0;
    for (out.items[1000..]) |s| sum += s * s;
    return @sqrt(sum / @as(f64, @floatFromInt(out.items.len - 1000)));
}

test "48 kHz to 16 kHz: speech passes, what would fold back is gone, length is right" {
    try std.testing.expectApproxEqAbs(@sqrt(0.5), try sineThrough(48_000, 1000), 0.01);
    try std.testing.expectApproxEqAbs(@sqrt(0.5), try sineThrough(48_000, 5000), 0.02);
    try std.testing.expect(try sineThrough(48_000, 12_000) < 0.01); // above 8 kHz
    try std.testing.expectApproxEqAbs(@sqrt(0.5), try sineThrough(44_100, 1000), 0.01);
    try std.testing.expectApproxEqAbs(@sqrt(0.5), try sineThrough(16_000, 1000), 0.01);

    var r: Resampler = .{};
    r.reset(48_000, 16_000);
    var out: std.ArrayList(f32) = .empty;
    defer out.deinit(std.testing.allocator);
    const zeros: [48_000]f32 = @splat(0);
    try r.feed(&zeros, &out, std.testing.allocator);
    try std.testing.expectApproxEqAbs(16_000.0, @as(f64, @floatFromInt(out.items.len)), 20);
}
