//! GCC-PHAT: how many samples one signal lags another, and how sure that is.
//! The cross-spectrum is whitened (phase only), so a room's echoes and a
//! voice's strong low end don't smear the peak; only a speech band is kept.

const std = @import("std");
const fft_mod = @import("fft.zig");
const Fft = fft_mod.Fft;
const Complex = fft_mod.Complex;

pub const Result = struct {
    lag: i32, // samples `y` is behind `x` (negative: ahead)
    confidence: f32, // peak over the mean |correlation| in the search range
};

const band_lo_hz = 150;
const band_hi_hz = 4000;

pub const Gcc = struct {
    fft: Fft,
    ref: []Complex, // spectrum of x
    work: []Complex,

    /// `n`: FFT size; signals may be up to n/2 long (zero-padded, so no wrap).
    pub fn init(gpa: std.mem.Allocator, n: usize) !Gcc {
        var fft = try Fft.init(gpa, n);
        errdefer fft.deinit(gpa);
        const ref = try gpa.alloc(Complex, n);
        errdefer gpa.free(ref);
        return .{ .fft = fft, .ref = ref, .work = try gpa.alloc(Complex, n) };
    }

    pub fn deinit(self: *Gcc, gpa: std.mem.Allocator) void {
        self.fft.deinit(gpa);
        gpa.free(self.ref);
        gpa.free(self.work);
    }

    pub fn setReference(self: *Gcc, x: []const f32) void {
        load(self.ref, x);
        self.fft.forward(self.ref);
    }

    /// Lag of `y` behind the reference, searched within ±max_lag samples.
    pub fn against(self: *Gcc, y: []const f32, max_lag: usize, rate: f32) Result {
        const n = self.fft.n;
        load(self.work, y);
        self.fft.forward(self.work);

        const bin_hz = rate / @as(f32, @floatFromInt(n));
        const lo: usize = @intFromFloat(band_lo_hz / bin_hz);
        const hi: usize = @min(@as(usize, @intFromFloat(band_hi_hz / bin_hz)), n / 2 - 1);
        for (self.work, self.ref, 0..) |*b, a, k| {
            const f = if (k <= n / 2) k else n - k; // real signals: mirrored bins
            if (f < lo or f > hi) {
                b.* = .{ .re = 0, .im = 0 };
                continue;
            }
            // conj(A) * B, whitened
            const re = a.re * b.re + a.im * b.im;
            const im = a.re * b.im - a.im * b.re;
            const mag = @sqrt(re * re + im * im) + 1e-20;
            b.* = .{ .re = re / mag, .im = im / mag };
        }
        self.fft.inverse(self.work);

        const range = @min(max_lag, n / 2 - 1);
        var best: f32 = -std.math.inf(f32);
        var best_lag: i32 = 0;
        var sum: f32 = 0;
        var lag: i32 = -@as(i32, @intCast(range));
        while (lag <= @as(i32, @intCast(range))) : (lag += 1) {
            const idx: usize = if (lag >= 0) @intCast(lag) else n - @as(usize, @intCast(-lag));
            const v = self.work[idx].re;
            sum += @abs(v);
            if (v > best) {
                best = v;
                best_lag = lag;
            }
        }
        const mean = sum / @as(f32, @floatFromInt(2 * range + 1));
        return .{ .lag = best_lag, .confidence = if (mean > 0) best / mean else 0 };
    }

    fn load(dst: []Complex, src: []const f32) void {
        std.debug.assert(src.len <= dst.len / 2);
        for (dst, 0..) |*d, i| d.* = .{ .re = if (i < src.len) src[i] else 0, .im = 0 };
    }
};

/// Deterministic white noise for tests.
pub fn noise(seed: u64, out: []f32) void {
    var s = seed;
    for (out) |*v| {
        s = s *% 6364136223846793005 +% 1442695040888963407;
        v.* = @as(f32, @floatFromInt(@as(u32, @truncate(s >> 33)))) / 2147483648.0 - 1.0;
    }
}

test "finds a delay, its sign, and low confidence for unrelated signals" {
    const gpa = std.testing.allocator;
    const len = 4096;
    var g = try Gcc.init(gpa, 2 * len);
    defer g.deinit(gpa);

    var src: [len + 100]f32 = undefined;
    noise(1, &src);
    var hiss: [len]f32 = undefined;
    noise(2, &hiss);

    // y[n] = x[n - 37] plus quieter independent noise
    const x = src[50 .. 50 + len];
    var y: [len]f32 = undefined;
    for (&y, 0..) |*v, i| v.* = src[50 + i - 37] + 0.3 * hiss[i];
    g.setReference(x);
    const r = g.against(&y, 300, 48000);
    try std.testing.expectEqual(@as(i32, 37), r.lag);
    try std.testing.expect(r.confidence > 20);

    // ahead by 20
    for (&y, 0..) |*v, i| v.* = src[50 + i + 20];
    try std.testing.expectEqual(@as(i32, -20), g.against(&y, 300, 48000).lag);

    // unrelated
    const u = g.against(&hiss, 300, 48000);
    try std.testing.expect(u.confidence < 6);
}
