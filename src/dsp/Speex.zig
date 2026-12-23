//! One mic's echo canceller: speexdsp's MDF (an adaptive filter in the frequency
//! domain, with double-talk handling). Speex works on fixed 10 ms frames of 16-bit
//! samples; PipeWire's cycles are any length, so samples queue up to a frame and the
//! cleaned ones come out one frame later: a constant latency of `frame` samples.
//!
//! With `suppress`, speexdsp's preprocessor then suppresses the echo the canceller left
//! (the residual: what the adaptive filter can't model, e.g. the speaker's distortion),
//! from the canceller's own estimate of it; its gain control and dereverb stay off and
//! its denoiser takes off at most 1 dB. It takes ~5 dB more echo out, and while the
//! speaker plays ~6 dB of a voice over it too; without it the canceller is linear only.
//!
//! `mic` is what the mic heard; `ref` is what the speaker played, lined up so its echo
//! in `mic` comes a little after it (Echo.zig does that). Realtime-safe after init.

const std = @import("std");
const c = @import("speex"); // speex.h, translated by build.zig

const Speex = @This();

pub const max_quantum = 8192;
const cap = 1 << 15; // queue length: a frame + the largest cycle, with room

state: *c.SpeexEchoState,
pre: ?*c.SpeexPreprocessState, // the residual echo suppressor (null: none)
frame: usize,
// queued input (mic, ref) not yet a whole frame, and cleaned output not yet taken
mic_q: [cap]f32 = undefined,
ref_q: [cap]f32 = undefined,
in_len: usize = 0,
out_q: [cap]f32 = undefined,
out_r: usize = 0,
out_w: usize = 0,
mic16: [max_frame]i16 = undefined,
ref16: [max_frame]i16 = undefined,
out16: [max_frame]i16 = undefined,

const max_frame = 4096;

/// `frame_ms` per frame, `tail_ms` of echo it can follow (room reverb + leftover delay).
pub fn init(self: *Speex, rate: u32, frame_ms: u32, tail_ms: u32, suppress: bool) !void {
    const frame: usize = rate * frame_ms / 1000;
    std.debug.assert(frame <= max_frame);
    const tail: c_int = @intCast(rate * tail_ms / 1000);
    const st = c.speex_echo_state_init(@intCast(frame), tail) orelse return error.OutOfMemory;
    var r: c_int = @intCast(rate);
    _ = c.speex_echo_ctl(st, c.SPEEX_ECHO_SET_SAMPLING_RATE, &r);
    errdefer c.speex_echo_state_destroy(st);
    const pre = if (suppress) try suppressor(st, frame, rate) else null;
    self.* = .{ .state = st, .pre = pre, .frame = frame };
    // one frame of silence ahead: output can always be taken as soon as input is given
    @memset(self.out_q[0..frame], 0);
    self.out_w = frame;
}

/// The residual echo suppressor, following the canceller `st`.
fn suppressor(st: *c.SpeexEchoState, frame: usize, rate: u32) !*c.SpeexPreprocessState {
    const pre = c.speex_preprocess_state_init(@intCast(frame), @intCast(rate)) orelse return error.OutOfMemory;
    // Its gains apply only with the denoiser on: on, but taking off at most 1 dB of noise
    var on: c_int = 1;
    var noise_db: c_int = -1;
    _ = c.speex_preprocess_ctl(pre, c.SPEEX_PREPROCESS_SET_DENOISE, &on);
    _ = c.speex_preprocess_ctl(pre, c.SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &noise_db);
    var off: c_int = 0;
    _ = c.speex_preprocess_ctl(pre, c.SPEEX_PREPROCESS_SET_AGC, &off);
    _ = c.speex_preprocess_ctl(pre, c.SPEEX_PREPROCESS_SET_DEREVERB, &off);
    _ = c.speex_preprocess_ctl(pre, c.SPEEX_PREPROCESS_SET_ECHO_STATE, st);
    return pre;
}

pub fn deinit(self: *Speex) void {
    if (self.pre) |p| c.speex_preprocess_state_destroy(p);
    c.speex_echo_state_destroy(self.state);
}

/// Takes this cycle's `mic` and `ref` (same length), writes as many cleaned samples
/// into `out` (from one frame ago).
pub fn process(self: *Speex, mic: []const f32, ref: []const f32, out: []f32) void {
    for (mic, ref) |m, r| {
        self.mic_q[self.in_len] = m;
        self.ref_q[self.in_len] = r;
        self.in_len += 1;
        if (self.in_len == self.frame) {
            self.cancel();
            self.in_len = 0;
        }
    }
    for (out) |*o| {
        o.* = self.out_q[self.out_r % cap];
        self.out_r += 1;
    }
}

fn cancel(self: *Speex) void {
    const f = self.frame;
    for (0..f) |i| {
        self.mic16[i] = to16(self.mic_q[i]);
        self.ref16[i] = to16(self.ref_q[i]);
    }
    c.speex_echo_cancellation(self.state, &self.mic16, &self.ref16, &self.out16);
    if (self.pre) |p| _ = c.speex_preprocess_run(p, &self.out16); // the residual echo
    for (0..f) |i| {
        self.out_q[self.out_w % cap] = @as(f32, @floatFromInt(self.out16[i])) / 32768.0;
        self.out_w += 1;
    }
}

fn to16(x: f32) i16 {
    return @intFromFloat(std.math.clamp(x * 32768.0, -32768.0, 32767.0));
}

/// Forget what it learned (the echo path changed beyond following, e.g. a new delay).
pub fn reset(self: *Speex) void {
    c.speex_echo_state_reset(self.state);
}

test "a pure echo is cancelled" {
    var s: Speex = undefined;
    try s.init(48000, 10, 100, false);
    defer s.deinit();
    // the reference: white noise; the mic: the same, 5 ms later at half level
    const n = 48000 * 4;
    const ref = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(ref);
    const mic = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(mic);
    var rng = std.Random.DefaultPrng.init(1);
    for (ref) |*x| x.* = (rng.random().float(f32) - 0.5) * 0.5;
    for (mic, 0..) |*y, i| y.* = if (i >= 240) ref[i - 240] * 0.5 else 0;
    const out = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(out);
    var i: usize = 0;
    while (i < n) : (i += 256) s.process(mic[i..@min(i + 256, n)], ref[i..@min(i + 256, n)], out[i..@min(i + 256, n)]);
    // the last second: the echo down by more than 20 dB
    var e_in: f64 = 0;
    var e_out: f64 = 0;
    for (n - 48000..n) |k| {
        e_in += mic[k - 480] * mic[k - 480];
        e_out += out[k] * out[k];
    }
    try std.testing.expect(e_out < e_in / 100);
}

test "with the speaker silent, what the mic hears passes as it was" {
    var s: Speex = undefined;
    try s.init(48000, 10, 100, false);
    defer s.deinit();
    // the mic: a voice-like sound (noise bursts, 300 ms on, 200 off); the reference: silence
    const n = 48000 * 4;
    const mic = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(mic);
    const ref = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(ref);
    @memset(ref, 0);
    var rng = std.Random.DefaultPrng.init(2);
    for (mic, 0..) |*y, i| y.* = if (i % 24000 < 14400) (rng.random().float(f32) - 0.5) * 0.3 else 0.0005 * (rng.random().float(f32) - 0.5);
    const out = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(out);
    var i: usize = 0;
    while (i < n) : (i += 256) s.process(mic[i..@min(i + 256, n)], ref[i..@min(i + 256, n)], out[i..@min(i + 256, n)]);
    // the last two seconds: within 1 dB
    var e_in: f64 = 0;
    var e_out: f64 = 0;
    for (n - 96000..n) |k| {
        e_in += mic[k - 480] * mic[k - 480];
        e_out += out[k] * out[k];
    }
    const db = 10 * std.math.log10(e_out / e_in);
    try std.testing.expect(@abs(db) < 1);
}
