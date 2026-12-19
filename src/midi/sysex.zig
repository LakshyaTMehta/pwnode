//! Our own messages as SysEx, under manufacturer ID 0x7D (non-commercial):
//!   data = 7D <payload>
//!
//! Two kinds:
//!   sysex7  type 0x3, 2 words, up to 6 data bytes each, 7-bit only (JSON
//!           with \u escapes). Survives conversion to MIDI 1.0: old ports,
//!           RTP-MIDI between hosts.
//!   sysex8  type 0x5, 4 words, up to 13 data bytes each (after a stream ID
//!           byte, 0 here), 8-bit: raw UTF-8. UMP only.
//!
//! A message is one packet (status "complete") or start, continue..., end.

const std = @import("std");
const Packet = @import("ump.zig").Packet;

pub const manufacturer: u8 = 0x7D;

pub const Kind = enum {
    sysex7,
    sysex8,

    fn per(k: Kind) usize {
        return if (k == .sysex7) 6 else 13;
    }
};

const Status = enum(u4) { complete = 0, start = 1, @"continue" = 2, end = 3 };

/// Splits one payload into packets.
pub const Encoder = struct {
    kind: Kind,
    group: u4 = 0,
    payload: []const u8,
    pos: usize = 0, // into 7D ++ payload
    done: bool = false,

    /// error.NotAscii: sysex7 can't carry bytes >= 0x80.
    pub fn init(kind: Kind, group: u4, payload: []const u8) !Encoder {
        if (kind == .sysex7) for (payload) |b| if (b >= 0x80) return error.NotAscii;
        return .{ .kind = kind, .group = group, .payload = payload };
    }

    /// The next packet; null when the whole payload is out.
    pub fn next(e: *Encoder) ?Packet {
        if (e.done) return null;
        const total = e.payload.len + 1;
        const n = @min(e.kind.per(), total - e.pos);
        const first = e.pos == 0;
        const last = e.pos + n == total;
        const status: Status = if (first and last) .complete else if (first) .start else if (last) .end else .@"continue";
        var data: [13]u8 = @splat(0);
        for (data[0..n], e.pos..) |*d, i| d.* = if (i == 0) manufacturer else e.payload[i - 1];
        e.pos += n;
        e.done = last;
        return switch (e.kind) {
            .sysex7 => pack(.{ 0x3, e.group, @intFromEnum(status), @intCast(n), data[0], data[1] }, data[2..6], 2),
            .sysex8 => pack(.{ 0x5, e.group, @intFromEnum(status), @intCast(n + 1), 0, data[0] }, data[1..13], 4),
        };
    }

    /// word 0: type, group, status, count, then two bytes; the rest: `bytes`, big-endian
    fn pack(head: struct { u4, u4, u4, u4, u8, u8 }, bytes: []const u8, words: usize) Packet {
        var p: Packet = .{};
        p.words[0] = @as(u32, head[0]) << 28 | @as(u32, head[1]) << 24 | @as(u32, head[2]) << 20 |
            @as(u32, head[3]) << 16 | @as(u32, head[4]) << 8 | head[5];
        for (1..words) |w| p.words[w] = std.mem.readInt(u32, bytes[(w - 1) * 4 ..][0..4], .big);
        return p;
    }
};

/// Puts packets back into payloads. One message at a time, kept in `buf`.
pub const Assembler = struct {
    buf: []u8,
    len: usize = 0,
    state: enum { idle, ours, skip } = .idle,

    pub fn init(buf: []u8) Assembler {
        return .{ .buf = buf };
    }

    /// Feeds one packet: the whole payload (without 7D) when it ends a
    /// message of ours, else null. Others' SysEx, notes etc. are ignored; a
    /// message too long for `buf` is dropped.
    pub fn feed(a: *Assembler, p: *const Packet) ?[]const u8 {
        var data: [13]u8 = undefined;
        const bytes = unpack(p, &data) orelse return null;
        const status: Status = @enumFromInt(@as(u4, @truncate(p.words[0] >> 20)));
        if (status == .complete or status == .start) {
            a.len = 0;
            a.state = if (bytes.len > 0 and bytes[0] == manufacturer) .ours else .skip;
            if (a.state == .ours) a.append(bytes[1..]);
        } else if (a.state == .ours) {
            a.append(bytes);
        }
        if ((status == .complete or status == .end) and a.state == .ours) {
            a.state = .idle;
            return a.buf[0..a.len];
        }
        if (status == .end) a.state = .idle;
        return null;
    }

    fn append(a: *Assembler, bytes: []const u8) void {
        if (a.len + bytes.len > a.buf.len) {
            a.state = .skip;
            return;
        }
        @memcpy(a.buf[a.len..][0..bytes.len], bytes);
        a.len += bytes.len;
    }

    /// The data bytes of a SysEx7 or SysEx8 packet; null for anything else.
    fn unpack(p: *const Packet, out: *[13]u8) ?[]const u8 {
        const w0 = p.words[0];
        const count: usize = @as(u4, @truncate(w0 >> 16));
        var all: [16]u8 = undefined;
        for (p.words, 0..) |w, i| std.mem.writeInt(u32, all[i * 4 ..][0..4], w, .big);
        switch (p.messageType()) {
            .data64 => { // bytes 2..7
                const n = @min(count, 6);
                @memcpy(out[0..n], all[2..][0..n]);
                return out[0..n];
            },
            .data128 => { // byte 2: stream ID (counted), bytes 3..15
                if (count == 0) return out[0..0];
                const n = @min(count - 1, 13);
                @memcpy(out[0..n], all[3..][0..n]);
                return out[0..n];
            },
            else => return null,
        }
    }
};

fn roundTrip(kind: Kind, payload: []const u8) !void {
    var e: Encoder = try .init(kind, 0, payload);
    var buf: [256]u8 = undefined;
    var a: Assembler = .init(&buf);
    var got: ?[]const u8 = null;
    while (e.next()) |p| {
        try std.testing.expect(got == null); // only the last packet completes it
        got = a.feed(&p);
    }
    try std.testing.expectEqualStrings(payload, got.?);
}

test "payloads of every length come back whole" {
    const text = "{\"text\":\"lights on\",\"src\":\"mic\",\"n\":12345678901234567890}";
    for (0..text.len) |n| {
        try roundTrip(.sysex7, text[0..n]);
        try roundTrip(.sysex8, text[0..n]);
    }
    try roundTrip(.sysex8, "caf\xc3\xa9 \xe2\x9c\x93"); // UTF-8: sysex8 only
    try std.testing.expectError(error.NotAscii, Encoder.init(.sysex7, 0, "caf\xc3\xa9"));
}

test "others' SysEx and notes are ignored" {
    var buf: [64]u8 = undefined;
    var a: Assembler = .init(&buf);
    const theirs: Packet = .{ .words = .{ 0x3003_4110, 0, 0, 0 } }; // complete, 3 bytes, ID 0x41
    try std.testing.expectEqual(null, a.feed(&theirs));
    const note = @import("ump.zig").noteOn(0, 0, 60, 1);
    try std.testing.expectEqual(null, a.feed(&note));
    try roundTrip(.sysex7, "after");
}

test "too long for the buffer: dropped" {
    var e: Encoder = try .init(.sysex7, 0, "0123456789abcdef");
    var buf: [8]u8 = undefined;
    var a: Assembler = .init(&buf);
    while (e.next()) |p| try std.testing.expectEqual(null, a.feed(&p));
}
