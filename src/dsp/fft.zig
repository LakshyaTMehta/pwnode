//! In-place radix-2 FFT on complex f32, for the lag tracker's correlations.

const std = @import("std");

pub const Complex = struct { re: f32, im: f32 };

pub const Fft = struct {
    n: usize,
    twiddle: []Complex, // e^(-2πik/n), k < n/2

    pub fn init(gpa: std.mem.Allocator, n: usize) !Fft {
        std.debug.assert(std.math.isPowerOfTwo(n));
        const twiddle = try gpa.alloc(Complex, n / 2);
        for (twiddle, 0..) |*w, k| {
            const a = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
            w.* = .{ .re = @floatCast(@cos(a)), .im = @floatCast(@sin(a)) };
        }
        return .{ .n = n, .twiddle = twiddle };
    }

    pub fn deinit(self: *Fft, gpa: std.mem.Allocator) void {
        gpa.free(self.twiddle);
    }

    pub fn forward(self: *const Fft, x: []Complex) void {
        self.transform(x, false);
    }

    /// Scaled by 1/n, so inverse(forward(x)) == x.
    pub fn inverse(self: *const Fft, x: []Complex) void {
        self.transform(x, true);
        const s = 1.0 / @as(f32, @floatFromInt(self.n));
        for (x) |*v| v.* = .{ .re = v.re * s, .im = v.im * s };
    }

    fn transform(self: *const Fft, x: []Complex, inverted: bool) void {
        const n = self.n;
        std.debug.assert(x.len == n);

        var j: usize = 0;
        for (1..n) |i| {
            var bit = n >> 1;
            while (j & bit != 0) : (bit >>= 1) j ^= bit;
            j ^= bit;
            if (i < j) std.mem.swap(Complex, &x[i], &x[j]);
        }

        var len: usize = 2;
        while (len <= n) : (len <<= 1) {
            const half = len / 2;
            const step = n / len;
            var start: usize = 0;
            while (start < n) : (start += len) {
                for (0..half) |k| {
                    var w = self.twiddle[k * step];
                    if (inverted) w.im = -w.im;
                    const a = x[start + k];
                    const b = x[start + k + half];
                    const t: Complex = .{ .re = b.re * w.re - b.im * w.im, .im = b.re * w.im + b.im * w.re };
                    x[start + k] = .{ .re = a.re + t.re, .im = a.im + t.im };
                    x[start + k + half] = .{ .re = a.re - t.re, .im = a.im - t.im };
                }
            }
        }
    }
};

test "matches a naive DFT and round-trips" {
    const gpa = std.testing.allocator;
    const n = 16;
    var fft = try Fft.init(gpa, n);
    defer fft.deinit(gpa);

    var x: [n]Complex = undefined;
    for (&x, 0..) |*v, i| v.* = .{ .re = @floatFromInt(i % 5), .im = @as(f32, @floatFromInt(i % 3)) - 1 };
    const orig = x;
    fft.forward(&x);

    for (0..n) |k| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (orig, 0..) |v, t| {
            const a = -2.0 * std.math.pi * @as(f64, @floatFromInt(k * t)) / n;
            re += v.re * @cos(a) - v.im * @sin(a);
            im += v.re * @sin(a) + v.im * @cos(a);
        }
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(re)), x[k].re, 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(im)), x[k].im, 1e-3);
    }

    fft.inverse(&x);
    for (orig, x) |a, b| {
        try std.testing.expectApproxEqAbs(a.re, b.re, 1e-4);
        try std.testing.expectApproxEqAbs(a.im, b.im, 1e-4);
    }
}
