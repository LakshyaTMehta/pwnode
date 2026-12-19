//! Universal MIDI Packets (MIDI 2.0): 1-4 32-bit words. The first word's
//! top nibble is the message type, which fixes the length; the next nibble
//! is the group (0-15, like 16 virtual cables).

const std = @import("std");

pub const MessageType = enum(u4) {
    utility = 0x0, // 1 word: JR clock/timestamps, NOOP
    system = 0x1, // 1 word: clock, start/stop
    midi1 = 0x2, // 1 word: MIDI 1.0 channel voice
    data64 = 0x3, // 2 words: SysEx7
    midi2 = 0x4, // 2 words: MIDI 2.0 channel voice (16-bit velocity, 32-bit controllers)
    data128 = 0x5, // 4 words: SysEx8, mixed data sets
    flex = 0xD, // 4 words: tempo, lyrics, text
    stream = 0xF, // 4 words: endpoint discovery
    _,

    /// Words in a packet of this type (as spa_ump_message_size).
    pub fn words(t: MessageType) u3 {
        return switch (@intFromEnum(t)) {
            0x0, 0x1, 0x2, 0x6, 0x7 => 1,
            0x3, 0x4, 0x8, 0x9, 0xA => 2,
            0xB, 0xC => 3,
            else => 4,
        };
    }
};

/// One message.
pub const Packet = struct {
    t: u64 = 0, // ns, PipeWire's clock: when it arrived (inputs); unused on outputs
    words: [4]u32 = @splat(0),

    pub fn messageType(p: Packet) MessageType {
        return @enumFromInt(@as(u4, @truncate(p.words[0] >> 28)));
    }
    pub fn group(p: Packet) u4 {
        return @truncate(p.words[0] >> 24);
    }
    pub fn len(p: Packet) u3 {
        return p.messageType().words();
    }
    /// The status nibble of a channel voice message (0x9: note on, 0xB: controller, ...).
    pub fn status(p: Packet) u4 {
        return @truncate(p.words[0] >> 20);
    }
    pub fn channel(p: Packet) u4 {
        return @truncate(p.words[0] >> 16);
    }
};

// --- MIDI 2.0 channel voice (type 0x4) --------------------------------------

fn voice(group: u4, status_: u4, channel: u4, a: u8, b: u8, second: u32) Packet {
    return .{ .words = .{
        0x4000_0000 | @as(u32, group) << 24 | @as(u32, status_) << 20 | @as(u32, channel) << 16 | @as(u32, a) << 8 | b,
        second,
        0,
        0,
    } };
}

pub fn noteOn(group: u4, channel: u4, note: u7, velocity: u16) Packet {
    return voice(group, 0x9, channel, note, 0, @as(u32, velocity) << 16);
}

pub fn noteOff(group: u4, channel: u4, note: u7, velocity: u16) Packet {
    return voice(group, 0x8, channel, note, 0, @as(u32, velocity) << 16);
}

pub fn controlChange(group: u4, channel: u4, index: u7, value: u32) Packet {
    return voice(group, 0xB, channel, index, 0, value);
}

test "note on: type, length, fields" {
    const p = noteOn(0, 0, 60, 0xFFFF);
    try std.testing.expectEqual(0x4090_3C00, p.words[0]);
    try std.testing.expectEqual(0xFFFF_0000, p.words[1]);
    try std.testing.expectEqual(MessageType.midi2, p.messageType());
    try std.testing.expectEqual(2, p.len());
    try std.testing.expectEqual(0x9, p.status());
}
