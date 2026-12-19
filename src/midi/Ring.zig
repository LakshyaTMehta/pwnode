//! MIDI packets from one writer to any number of readers, without locks.
//!
//! Each slot carries the number of the packet in it (a sequence lock): a
//! reader checks it before and after copying, so a packet overwritten
//! meanwhile is noticed and skipped (counted as lost), never handed out torn.
//! The writer never waits: it overwrites the oldest slot.

const std = @import("std");
const Packet = @import("ump.zig").Packet;

const Ring = @This();

const Slot = struct {
    seq: std.atomic.Value(u64) = .init(0), // packet number + 1; 0 while being written
    t: std.atomic.Value(u64) = .init(0),
    words: [4]std.atomic.Value(u32) = @splat(.init(0)),
};

slots: []Slot, // a power of two
written: std.atomic.Value(u64) = .init(0),

pub fn init(slots: []Slot) Ring {
    std.debug.assert(std.math.isPowerOfTwo(slots.len));
    @memset(slots, .{});
    return .{ .slots = slots };
}

pub const SlotType = Slot;

/// The writer: appends one packet.
pub fn write(r: *Ring, p: Packet) void {
    const i = r.written.load(.monotonic);
    const s = &r.slots[i & (r.slots.len - 1)];
    _ = s.seq.swap(0, .acq_rel); // readers see "being written" before any new word
    s.t.store(p.t, .monotonic);
    for (&s.words, p.words) |*w, v| w.store(v, .monotonic);
    s.seq.store(i + 1, .release);
    r.written.store(i + 1, .release);
}

/// A reader's place in the ring.
pub const Cursor = struct {
    at: u64,
    /// Packets skipped: this reader fell behind, or they were overwritten mid-copy.
    lost: u64 = 0,

    /// The next packet, or null when there is none yet.
    pub fn take(c: *Cursor, r: *const Ring) ?Packet {
        while (true) {
            const w = r.written.load(.acquire);
            if (w == c.at) return null;
            if (w - c.at > r.slots.len) {
                c.lost += w - r.slots.len - c.at;
                c.at = w - r.slots.len;
            }
            const s = &r.slots[c.at & (r.slots.len - 1)];
            if (s.seq.load(.acquire) == c.at + 1) {
                var p: Packet = .{ .t = s.t.load(.monotonic) };
                for (&p.words, &s.words) |*v, *word| v.* = word.load(.monotonic);
                // a read-modify-write: the loads above can't move after it
                if (@constCast(&s.seq).fetchAdd(0, .acq_rel) == c.at + 1) {
                    c.at += 1;
                    return p;
                }
            }
            c.lost += 1; // overwritten under us: skip it
            c.at += 1;
        }
    }
};

/// A cursor at "now": it sees packets written from here on.
pub fn cursor(r: *const Ring) Cursor {
    return .{ .at = r.written.load(.acquire) };
}

test "in order; a slow reader skips the overwritten" {
    var slots: [4]Slot = undefined;
    var r: Ring = .init(&slots);
    var c = r.cursor();
    for (0..6) |i| r.write(.{ .t = i, .words = .{ @intCast(i), 0, 0, 0 } });
    try std.testing.expectEqual(2, c.take(&r).?.t); // 0 and 1 were overwritten
    try std.testing.expectEqual(2, c.lost);
    for (3..6) |i| try std.testing.expectEqual(i, c.take(&r).?.t);
    try std.testing.expectEqual(null, c.take(&r));
}
