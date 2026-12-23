//! An echo canceller for up to `inputs` mics: each mic minus what a speaker played
//! (the reference), so whoever listens doesn't hear the speaker's music and voice.
//! Per mic:
//!
//!   EchoLag finds how late the mic hears the speaker, compared with the reference
//!   -> the reference or the mic is delayed, so the echo comes `lead_ms` after the
//!      reference (a canceller can only remove what it has already been given)
//!   -> Speex removes the echo (it follows the rest: the room's reverb, small drift)
//!
//! Every mic comes out `frame_ms` later (Speex's frames) plus its own delay, if any;
//! a mixer downstream lines the mics up again (room-mic's does). Until a mic's lag is known,
//! nothing is delayed and Speex follows what it can within its tail.

const std = @import("std");
const Delay = @import("delay.zig").Delay;
const Speex = @import("Speex.zig");
const EchoLag = @import("EchoLag.zig");

pub const inputs = EchoLag.inputs;
const frame_ms = 10;
const tail_ms = 200;
const lead_ms = 20; // the echo this long after the reference, inside the tail
const steady_ms = 5; // a lag that moves less than this keeps the delays as they are
const fade_ms = 20;
const max_quantum = Speex.max_quantum;

const Echo = @This();

rate: u32,
lag: *EchoLag,
speex: [inputs]Speex,
mic_delay: [inputs]Delay,
ref_delay: [inputs]Delay,
set_lag: [inputs]?i32 = @splat(null), // the lag the delays are set for
// Each mic's echo reduction, for the meters: power before and after Speex while the
// speaker plays, summed over a second, then the dB of the last whole second
pow_in: [inputs]f64 = @splat(0),
pow_out: [inputs]f64 = @splat(0),
pow_n: usize = 0,
reduction_db: [inputs]f32 = @splat(std.math.nan(f32)),
ref_buf: [max_quantum]f32 = undefined,
mic_buf: [max_quantum]f32 = undefined,

/// On the heap (~10 MB: a delay line pair and a canceller per mic).
/// `suppress`: each mic's residual echo suppressor too (Speex.zig).
pub fn create(gpa: std.mem.Allocator, rate: u32, suppress: bool) !*Echo {
    const e = try gpa.create(Echo);
    errdefer gpa.destroy(e);
    e.rate = rate;
    e.set_lag = @splat(null);
    e.lag = try EchoLag.create(gpa, @floatFromInt(rate));
    errdefer e.lag.destroy(gpa);
    const fade: usize = rate * fade_ms / 1000;
    for (0..inputs) |i| {
        try e.speex[i].init(rate, frame_ms, tail_ms, suppress);
        e.mic_delay[i].init(fade);
        e.ref_delay[i].init(fade);
    }
    return e;
}

pub fn destroy(e: *Echo, gpa: std.mem.Allocator) void {
    for (&e.speex) |*s| s.deinit();
    e.lag.destroy(gpa);
    gpa.destroy(e);
}

/// Cleans each mic in place, given this cycle's reference. Audio thread.
pub fn process(e: *Echo, ref: []const f32, mics: [inputs]?[]f32) void {
    const n = ref.len;
    var heard: [inputs]?[]const f32 = @splat(null);
    for (mics, 0..) |m, i| heard[i] = m;
    e.lag.record(ref, heard);

    // the speaker plays (the reference isn't silence): only then is a mic's power echo
    var ref_pow: f64 = 0;
    for (ref) |x| ref_pow += x * x;
    const playing = ref_pow / @as(f64, @floatFromInt(@max(n, 1))) > 1e-6;

    const lead: i32 = @intCast(e.rate * lead_ms / 1000);
    const steady: i32 = @intCast(e.rate * steady_ms / 1000);
    for (mics, 0..) |m, i| {
        const mic = m orelse continue;
        // nothing linked (silence throughout): nothing to cancel, Speex stays idle
        if (std.mem.allEqual(f32, mic, 0)) continue;
        // the delays for the latest lag: whichever side comes first waits. A small
        // change (a reading a sample or two off) stays inside the lead: re-aligning
        // would throw away what Speex has learned
        if (e.lag.lag(i)) |l| if (e.set_lag[i] == null or @abs(l - e.set_lag[i].?) > steady) {
            const wait = l - lead; // > 0: the reference waits; < 0: the mic does
            e.ref_delay[i].set(@intCast(@max(wait, 0)));
            e.mic_delay[i].set(@intCast(@max(-wait, 0)));
            e.set_lag[i] = l;
        };
        e.ref_delay[i].process(ref, e.ref_buf[0..n]);
        e.mic_delay[i].process(mic, e.mic_buf[0..n]);
        e.speex[i].process(e.mic_buf[0..n], e.ref_buf[0..n], mic);
        if (playing) {
            for (e.mic_buf[0..n]) |x| e.pow_in[i] += x * x;
            for (mic) |y| e.pow_out[i] += y * y;
        }
    }
    if (playing) e.pow_n += n;
    if (e.pow_n >= e.rate) { // a second of the speaker playing: each mic's reduction
        for (0..inputs) |i| {
            e.reduction_db[i] = if (e.pow_in[i] > 0 and e.pow_out[i] > 0)
                @floatCast(10 * std.math.log10(e.pow_in[i] / e.pow_out[i]))
            else
                std.math.nan(f32);
        }
        e.pow_in = @splat(0);
        e.pow_out = @splat(0);
        e.pow_n = 0;
    }
}

/// The lag measurement: `due` on the audio thread, `work` on the
/// worker, `finish` on the audio thread.
pub fn due(e: *Echo) bool {
    return e.lag.due();
}
pub fn work(e: *Echo) void {
    e.lag.work();
}
pub fn finish(e: *Echo) void {
    e.lag.finish();
}

/// Mic `i`'s echo reduction over the last second the speaker played, in dB (NaN: none
/// yet). While someone talks it reads low: their voice isn't echo and stays.
pub fn reductionDb(e: *const Echo, i: usize) f32 {
    return e.reduction_db[i];
}

/// Mic `i`'s echo lag in ms (NaN: not measured yet), for the meters.
pub fn lagMs(e: *const Echo, i: usize) f32 {
    const l = e.lag.lag(i) orelse return std.math.nan(f32);
    return @as(f32, @floatFromInt(l)) * 1000 / @as(f32, @floatFromInt(e.rate));
}
