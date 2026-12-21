//! Video frames from one writer (PipeWire's thread) to any number of readers.
//!
//! A few slots, each with its own memory, sized when the port is made (the
//! realtime thread can't allocate). The writer copies a frame into a free
//! slot; a reader *pins* the slot it reads, so a slow reader (pose
//! inference, an encoder) never has its frame overwritten mid-use. With
//! every slot pinned or being read, a new frame is dropped (counted).
//!
//! Each slot's `state`: `writing` while the writer fills it, else how many
//! readers pin it. The writer only takes a slot whose state is 0; a reader
//! pins with a compare-and-swap, then checks the slot still holds the frame
//! it wanted (else lets go and looks again). Never blocks, never allocates.

const std = @import("std");

const Ring = @This();

pub const writing: u32 = 1 << 31;

/// What a frame is, besides its bytes (fixed while the slot is pinned).
pub const Meta = struct {
    format: c_int = 0, // enum pwn_video_format
    width: u32 = 0,
    height: u32 = 0,
    t: u64 = 0, // ns, PipeWire's clock
    blocks: u8 = 0, // 1-4: how the bytes are split (see Frame)
    offset: [4]u32 = @splat(0),
    size: [4]u32 = @splat(0),
    stride: [4]u32 = @splat(0),
};

pub const Slot = struct {
    seq: std.atomic.Value(u64) = .init(0), // frame number + 1; 0: never written
    state: std.atomic.Value(u32) = .init(0),
    meta: Meta = .{},
    data: []u8 = &.{},
};

slots: []Slot,
written: std.atomic.Value(u64) = .init(0), // frames stored so far
dropped: std.atomic.Value(u64) = .init(0), // frames that found no free slot, or too big
next: usize = 0, // the writer's: where to look first

/// `slots` with `bytes` of memory each, from `buf` (slots.len * bytes).
pub fn init(slots: []Slot, buf: []u8, bytes: usize) Ring {
    std.debug.assert(buf.len >= slots.len * bytes);
    for (slots, 0..) |*s, i| s.* = .{ .data = buf[i * bytes ..][0..bytes] };
    return .{ .slots = slots };
}

/// The writer: stores one frame given as up to 4 blocks; false if dropped.
pub fn write(r: *Ring, meta: Meta, blocks: []const []const u8) bool {
    const slot = r.take() orelse {
        _ = r.dropped.fetchAdd(1, .monotonic);
        return false;
    };
    var m = meta;
    m.blocks = @intCast(blocks.len);
    var at: usize = 0;
    for (blocks, 0..) |b, i| {
        if (b.len > slot.data.len - at) { // bigger than a slot: Options.max_bytes
            slot.state.store(0, .release);
            _ = r.dropped.fetchAdd(1, .monotonic);
            return false;
        }
        @memcpy(slot.data[at..][0..b.len], b);
        m.offset[i] = @intCast(at);
        m.size[i] = @intCast(b.len);
        at += b.len;
    }
    slot.meta = m;
    const n = r.written.load(.monotonic) + 1;
    slot.seq.store(n, .release);
    slot.state.store(0, .release); // free for readers
    r.written.store(n, .release);
    return true;
}

/// A slot no reader pins, marked as being written; null if none.
fn take(r: *Ring) ?*Slot {
    for (0..r.slots.len) |k| {
        const i = (r.next + k) % r.slots.len;
        const s = &r.slots[i];
        if (s.state.cmpxchgStrong(0, writing, .acquire, .monotonic) == null) {
            s.seq.store(0, .release); // readers looking for its old frame let go
            r.next = (i + 1) % r.slots.len;
            return s;
        }
    }
    return null;
}

/// Which frame `pin` looks for.
pub const Which = enum { oldest, newest };

/// Pins the slot holding the oldest (`.oldest`) or newest (`.newest`)
/// frame after frame number `after`; null when there is none.
pub fn pin(r: *Ring, after: u64, which: Which) ?*Slot {
    while (true) {
        var best: ?*Slot = null;
        var best_seq: u64 = 0;
        for (r.slots) |*s| {
            const seq = s.seq.load(.acquire);
            if (seq == 0 or seq <= after) continue;
            const better = best == null or (if (which == .oldest) seq < best_seq else seq > best_seq);
            if (better) {
                best = s;
                best_seq = seq;
            }
        }
        const s = best orelse return null;
        var st = s.state.load(.acquire);
        while (st & writing == 0) {
            st = s.state.cmpxchgWeak(st, st + 1, .acq_rel, .acquire) orelse break;
        } else continue; // being rewritten: look again
        if (s.seq.load(.acquire) == best_seq) return s;
        unpin(s); // rewritten before we pinned it: look again
    }
}

pub fn unpin(s: *Slot) void {
    _ = s.state.fetchSub(1, .release);
}

test "a pinned frame is not overwritten; with every slot pinned, frames drop" {
    var slots: [2]Slot = undefined;
    var buf: [8]u8 = undefined;
    var r: Ring = .init(&slots, &buf, 4);
    try std.testing.expect(r.write(.{ .width = 1 }, &.{"ab"}));
    const a = r.pin(0, .newest).?;
    try std.testing.expectEqualStrings("ab", a.data[0..a.meta.size[0]]);
    try std.testing.expect(r.write(.{ .width = 2 }, &.{"cd"})); // the other slot
    const b = r.pin(1, .newest).?;
    try std.testing.expect(!r.write(.{ .width = 3 }, &.{"ef"})); // both pinned: dropped
    try std.testing.expectEqual(1, r.dropped.load(.monotonic));
    try std.testing.expectEqualStrings("ab", a.data[0..2]); // still there
    unpin(a);
    try std.testing.expect(r.write(.{ .width = 3 }, &.{ "e", "f" })); // into a's slot, two blocks
    unpin(b);
    const c = r.pin(2, .oldest).?;
    try std.testing.expectEqual(3, c.meta.width);
    try std.testing.expectEqual(2, c.meta.blocks);
    try std.testing.expectEqual(3, c.seq.load(.monotonic));
    unpin(c);
    try std.testing.expectEqual(null, r.pin(3, .newest));
}

test "too big for a slot: dropped, slot freed" {
    var slots: [1]Slot = undefined;
    var buf: [2]u8 = undefined;
    var r: Ring = .init(&slots, &buf, 2);
    try std.testing.expect(!r.write(.{}, &.{"abc"}));
    try std.testing.expect(r.write(.{}, &.{"ab"}));
}
