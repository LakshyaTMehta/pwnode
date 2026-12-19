//! Samples from one writer to any number of readers, without locks.
//!
//! The writer never waits: it overwrites the oldest samples. Each reader has
//! its own Cursor; one that falls behind skips ahead and counts what it lost.
//! A reader copies, then checks the writer hasn't come round onto what it
//! copied meanwhile; if it has, the copy is thrown away (counted as lost).
//!
//! One write is at most `capacity / 4` samples (`max_write`): the writer may be
//! that far ahead of `written` while it stores, so readers keep that margin.

const std = @import("std");

const Ring = @This();

buf: []f32, // capacity: a power of two
written: std.atomic.Value(u64) = .init(0), // samples ever written
rate: std.atomic.Value(u32) = .init(0), // of the last write, Hz
end_ns: std.atomic.Value(u64) = .init(0), // time just after the last written sample

pub fn init(buf: []f32) Ring {
    std.debug.assert(std.math.isPowerOfTwo(buf.len));
    @memset(buf, 0);
    return .{ .buf = buf };
}

pub fn maxWrite(r: *const Ring) usize {
    return r.buf.len / 4;
}

/// How far behind `written` a reader may be and still read safely.
fn safe(r: *const Ring) u64 {
    return r.buf.len - r.maxWrite();
}

/// The writer: appends `samples` (at most `maxWrite`) at `rate`; `start_ns`
/// is the time of the first one.
pub fn write(r: *Ring, samples: []const f32, rate: u32, start_ns: u64) void {
    std.debug.assert(samples.len <= r.maxWrite());
    const mask = r.buf.len - 1;
    const w = r.written.load(.monotonic);
    for (samples, 0..) |s, i| @atomicStore(f32, &r.buf[(w + i) & mask], s, .monotonic);
    r.rate.store(rate, .monotonic);
    if (rate > 0) r.end_ns.store(start_ns + samples.len * std.time.ns_per_s / rate, .monotonic);
    r.written.store(w + samples.len, .release);
}

/// A reader's place in the ring.
pub const Cursor = struct {
    at: u64,
    /// Samples skipped because this reader fell behind.
    lost: u64 = 0,

    /// Moves up to `out.len` samples into `out`: how many (0: none yet, or
    /// the copy was overwritten and thrown away).
    pub fn take(c: *Cursor, r: *const Ring, out: []f32) usize {
        const mask = r.buf.len - 1;
        c.skipIfBehind(r, r.written.load(.acquire));
        const n: usize = @intCast(@min(out.len, r.written.load(.acquire) - c.at));
        for (out[0..n], 0..) |*o, i| o.* = @atomicLoad(f32, &r.buf[(c.at + i) & mask], .monotonic);
        // A read-modify-write: our loads above can't move after it (release),
        // and it sees the writer's latest `written`.
        const w = @constCast(&r.written).fetchAdd(0, .acq_rel);
        if (w - c.at > r.safe()) { // the writer came round onto what we copied
            c.skipIfBehind(r, w);
            return 0;
        }
        c.at += n;
        return n;
    }

    /// Samples ready to take.
    pub fn available(c: *const Cursor, r: *const Ring) u64 {
        return @min(r.written.load(.acquire) - c.at, r.safe());
    }

    /// Jumps to `keep` samples before the newest (dropping the rest, counted).
    pub fn keepLast(c: *Cursor, r: *const Ring, keep: u64) void {
        const w = r.written.load(.acquire);
        if (w - c.at > keep) {
            c.lost += w - keep - c.at;
            c.at = w - keep;
        }
    }

    fn skipIfBehind(c: *Cursor, r: *const Ring, w: u64) void {
        if (w - c.at > r.safe()) {
            c.lost += w - r.safe() - c.at;
            c.at = w - r.safe();
        }
    }

    /// The time of the next sample this cursor takes (from the writer's
    /// clock; approximate: rate and end time are read separately).
    pub fn time(c: *const Cursor, r: *const Ring) u64 {
        const rate = r.rate.load(.monotonic);
        if (rate == 0) return 0;
        const behind = r.written.load(.acquire) - c.at;
        return r.end_ns.load(.monotonic) -| behind * std.time.ns_per_s / rate;
    }
};

/// A cursor at "now": it sees samples written from here on.
pub fn cursor(r: *const Ring) Cursor {
    return .{ .at = r.written.load(.acquire) };
}

test "readers keep their own place; a slow one skips ahead and counts" {
    var buf: [64]f32 = undefined;
    var r: Ring = .init(&buf);
    var fast = r.cursor();
    var slow = r.cursor();
    var out: [64]f32 = undefined;

    const a: [4]f32 = .{ 1, 2, 3, 4 };
    r.write(&a, 48_000, 0);
    try std.testing.expectEqual(4, fast.take(&r, &out));
    try std.testing.expectEqualSlices(f32, &a, out[0..4]);

    for (0..20) |_| r.write(&a, 48_000, 0); // 80 more: slow is 84 behind, ring holds 64
    try std.testing.expectEqual(48, slow.take(&r, &out)); // 64 - 16 of margin
    try std.testing.expectEqual(36, slow.lost);
    try std.testing.expectEqual(48, fast.take(&r, &out));
    try std.testing.expectEqual(32, fast.lost);
}

test "a cursor at now sees only what comes after" {
    var buf: [16]f32 = undefined;
    var r: Ring = .init(&buf);
    r.write(&.{ 1, 2 }, 48_000, 0);
    var c = r.cursor();
    var out: [8]f32 = undefined;
    try std.testing.expectEqual(0, c.take(&r, &out));
    r.write(&.{3}, 48_000, 0);
    try std.testing.expectEqual(1, c.take(&r, &out));
    try std.testing.expectEqual(3, out[0]);
}
