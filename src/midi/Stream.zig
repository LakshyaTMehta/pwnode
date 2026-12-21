//! A MIDI port's stream: UMP packets in a Ring.
//!
//!   input port:  PipeWire's thread writes each message (`onIn`), readers take
//!   output port: the app `send`s (one thread), PipeWire's thread sends them
//!                at the next cycle (`onOut`)
//!
//! Lives on the heap; freed by its last holder (src/life.zig).

const std = @import("std");
const Life = @import("../life.zig").Life;
const Ring = @import("Ring.zig");
const Packet = @import("ump.zig").Packet;

const Stream = @This();

pub const Direction = enum { in, out };

pub const Options = struct {
    /// Packets the ring holds (rounded up to a power of two). A reader this
    /// far behind starts losing packets. A 1 KB JSON line is ~180 packets.
    packets: u32 = 4096,
    /// An output sends MIDI 1.0 bytes instead of UMP (a SysEx whole, F0..F7):
    /// for peers that take only those, like PipeWire's RTP-MIDI sink, which
    /// drops UMP. Messages MIDI 1.0 can't carry (SysEx8, MIDI 2.0 resolution)
    /// are lost or reduced.
    midi1: bool = false,
};

life: Life = .{},
gpa: std.mem.Allocator,
dir: Direction,
/// The port's id in src/pw/node.c; -1 until added.
id: c_int = -1,
ring: Ring,
play: Ring.Cursor = .{ .at = 0 }, // outputs: PipeWire's thread's place

pub fn create(gpa: std.mem.Allocator, dir: Direction, opts: Options) !*Stream {
    const slots = try gpa.alloc(Ring.SlotType, std.math.ceilPowerOfTwoAssert(u32, @max(opts.packets, 2)));
    errdefer gpa.free(slots);
    const s = try gpa.create(Stream);
    s.* = .{ .gpa = gpa, .dir = dir, .ring = .init(slots) };
    return s;
}

pub fn retain(s: *Stream) void {
    s.life.retain();
}

/// Lets go; frees the stream if this was the last holder.
pub fn release(s: *Stream) void {
    if (!s.life.release()) return;
    const gpa = s.gpa;
    gpa.free(s.ring.slots);
    gpa.destroy(s);
}

pub fn isClosed(s: *const Stream) bool {
    return s.life.isClosed();
}

/// Outputs: queues one packet for the next cycle. One sending thread per
/// stream. error.Closed: the port is gone.
pub fn send(s: *Stream, p: Packet) !void {
    std.debug.assert(s.dir == .out);
    if (s.isClosed()) return error.Closed;
    s.ring.write(p);
}

// --- PipeWire's realtime thread (src/pw/node.c callbacks) ----------------------

pub fn onIn(user: ?*anyopaque, words: [*c]const u32, n: u32, nsec: u64) callconv(.c) void {
    const s: *Stream = @ptrCast(@alignCast(user));
    var p: Packet = .{ .t = nsec };
    @memcpy(p.words[0..@min(n, 4)], words[0..@min(n, 4)]);
    s.ring.write(p);
}

pub fn onOut(user: ?*anyopaque, words: [*c]u32, max: u32) callconv(.c) u32 {
    const s: *Stream = @ptrCast(@alignCast(user));
    const p = s.play.take(&s.ring) orelse return 0;
    const len = @min(p.len(), max);
    @memcpy(words[0..len], p.words[0..len]);
    return len;
}

test "sent packets come out at the next cycle, whole" {
    const s = try create(std.testing.allocator, .out, .{ .packets = 8 });
    defer s.release();
    try s.send(.{ .words = .{ 0x4090_3C00, 0xFFFF_0000, 0, 0 } }); // MIDI 2.0 note on
    var words: [4]u32 = undefined;
    try std.testing.expectEqual(2, onOut(s, &words, 4));
    try std.testing.expectEqual(0x4090_3C00, words[0]);
    try std.testing.expectEqual(0, onOut(s, &words, 4));
}
