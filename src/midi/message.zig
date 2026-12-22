//! Ordinary MIDI messages (a controller's notes, knobs, clock) as JSON lines,
//! both ways:
//!   {"topic":"midi","type":"cc","channel":1,"control":7,"value":64}
//!   {"topic":"midi","type":"note_on","channel":1,"note":60,"velocity":100}
//!
//!   type           fields (all 0-127 but where said)
//!   note_on        channel, note, velocity       (a note on at velocity 0 comes in as note_off)
//!   note_off       channel, note, velocity
//!   poly_pressure  channel, note, value
//!   cc             channel, control, value
//!   program        channel, value
//!   pressure       channel, value
//!   pitch_bend     channel, value (-8192..8191, 0 = centre)
//!   clock, start, continue, stop, reset
//!
//! channel is 1-16, as controllers label them. Values are MIDI 1.0's: what
//! controllers send. MIDI 2.0 messages coming in are scaled down to them;
//! going out, messages are MIDI 1.0 packets (UMP type 2), which every peer
//! takes, RTP-MIDI too.

const std = @import("std");
const Packet = @import("ump.zig").Packet;

pub const Type = enum { note_on, note_off, poly_pressure, cc, program, pressure, pitch_bend, clock, start, @"continue", stop, reset };

pub const Message = struct {
    topic: []const u8 = "midi",
    type: Type,
    channel: ?u8 = null,
    note: ?u8 = null,
    control: ?u8 = null,
    velocity: ?u8 = null,
    value: ?i16 = null,
};

// --- from packets ----------------------------------------------------------

/// The message in a packet; null for anything else (SysEx, utility, ...).
pub fn decode(p: Packet) ?Message {
    const w = p.words;
    return switch (p.messageType()) {
        .system => system(@truncate(w[0] >> 16)),
        .midi1 => midi1(p.status(), p.channel(), @truncate((w[0] >> 8) & 0x7f), @truncate(w[0] & 0x7f)),
        .midi2 => midi2(p.status(), p.channel(), @truncate((w[0] >> 8) & 0x7f), w[1]),
        else => null,
    };
}

fn system(status: u8) ?Message {
    const t: Type = switch (status) {
        0xF8 => .clock,
        0xFA => .start,
        0xFB => .@"continue",
        0xFC => .stop,
        0xFF => .reset,
        else => return null,
    };
    return .{ .type = t };
}

fn midi1(status: u4, ch: u4, a: u7, b: u7) ?Message {
    const channel: u8 = @as(u8, ch) + 1;
    return switch (status) {
        0x8 => .{ .type = .note_off, .channel = channel, .note = a, .velocity = b },
        0x9 => .{ .type = if (b == 0) .note_off else .note_on, .channel = channel, .note = a, .velocity = b },
        0xA => .{ .type = .poly_pressure, .channel = channel, .note = a, .value = b },
        0xB => .{ .type = .cc, .channel = channel, .control = a, .value = b },
        0xC => .{ .type = .program, .channel = channel, .value = a },
        0xD => .{ .type = .pressure, .channel = channel, .value = a },
        0xE => .{ .type = .pitch_bend, .channel = channel, .value = @as(i16, @as(u14, b) << 7 | a) - 8192 },
        else => null,
    };
}

/// MIDI 2.0's 16- and 32-bit values, scaled to MIDI 1.0's.
fn midi2(status: u4, ch: u4, a: u7, second: u32) ?Message {
    const channel: u8 = @as(u8, ch) + 1;
    const v32: i16 = @intCast(second >> 25);
    return switch (status) {
        0x8 => .{ .type = .note_off, .channel = channel, .note = a, .velocity = @intCast(second >> 25) },
        0x9 => .{ .type = .note_on, .channel = channel, .note = a, .velocity = @intCast(second >> 25) },
        0xA => .{ .type = .poly_pressure, .channel = channel, .note = a, .value = v32 },
        0xB => .{ .type = .cc, .channel = channel, .control = a, .value = v32 },
        0xC => .{ .type = .program, .channel = channel, .value = @intCast((second >> 24) & 0x7f) },
        0xD => .{ .type = .pressure, .channel = channel, .value = v32 },
        0xE => .{ .type = .pitch_bend, .channel = channel, .value = @as(i16, @intCast(second >> 18)) - 8192 },
        else => null,
    };
}

/// The message as a JSON line into `out` (no newline).
pub fn write(m: Message, out: *std.Io.Writer) !void {
    try std.json.Stringify.value(m, .{ .emit_null_optional_fields = false }, out);
}

// --- to packets ------------------------------------------------------------

/// A JSON line as a message: error.NotMidi when it isn't one (no
/// "topic":"midi", or no "type"), error.Invalid when it is one but a field is
/// missing or out of range.
pub fn parse(line: []const u8) !Message {
    var buf: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const Wire = struct { topic: ?[]const u8 = null, type: ?[]const u8 = null, channel: ?i64 = null, note: ?i64 = null, control: ?i64 = null, velocity: ?i64 = null, value: ?i64 = null };
    const w = std.json.parseFromSliceLeaky(Wire, fba.allocator(), line, .{ .ignore_unknown_fields = true }) catch return error.NotMidi;
    if (w.topic == null or !std.mem.eql(u8, w.topic.?, "midi") or w.type == null) return error.NotMidi;
    const t = std.meta.stringToEnum(Type, w.type.?) orelse return error.Invalid;
    var m: Message = .{ .type = t };
    if (@intFromEnum(t) >= @intFromEnum(Type.clock)) return m; // system: no fields
    m.channel = try field(w.channel, 1, 16);
    switch (t) {
        .note_on, .note_off => {
            m.note = try field(w.note, 0, 127);
            m.velocity = if (w.velocity == null and t == .note_off) 0 else try field(w.velocity, 0, 127);
        },
        .poly_pressure => {
            m.note = try field(w.note, 0, 127);
            m.value = try field(w.value, 0, 127);
        },
        .cc => {
            m.control = try field(w.control, 0, 127);
            m.value = try field(w.value, 0, 127);
        },
        .program, .pressure => m.value = try field(w.value, 0, 127),
        .pitch_bend => m.value = @intCast(try rangeOf(w.value, -8192, 8191)),
        else => unreachable,
    }
    return m;
}

fn rangeOf(v: ?i64, lo: i64, hi: i64) !i64 {
    const x = v orelse return error.Invalid;
    if (x < lo or x > hi) return error.Invalid;
    return x;
}
fn field(v: ?i64, lo: i64, hi: i64) !u8 {
    return @intCast(try rangeOf(v, lo, hi));
}

/// The message as one MIDI 1.0 packet (UMP type 2, or 1 for system).
pub fn encode(m: Message, group: u4) Packet {
    const g: u32 = group;
    if (m.channel == null) {
        const status: u32 = switch (m.type) {
            .clock => 0xF8,
            .start => 0xFA,
            .@"continue" => 0xFB,
            .stop => 0xFC,
            else => 0xFF,
        };
        return .{ .words = .{ 0x1000_0000 | g << 24 | status << 16, 0, 0, 0 } };
    }
    const status: u32, const a: u32, const b: u32 = switch (m.type) {
        .note_on => .{ 0x9, m.note.?, m.velocity.? },
        .note_off => .{ 0x8, m.note.?, m.velocity.? },
        .poly_pressure => .{ 0xA, m.note.?, @intCast(m.value.?) },
        .cc => .{ 0xB, m.control.?, @intCast(m.value.?) },
        .program => .{ 0xC, @intCast(m.value.?), 0 },
        .pressure => .{ 0xD, @intCast(m.value.?), 0 },
        .pitch_bend => blk: {
            const v: u32 = @intCast(@as(i32, m.value.?) + 8192);
            break :blk .{ 0xE, v & 0x7f, v >> 7 };
        },
        else => unreachable,
    };
    const ch: u32 = m.channel.? - 1;
    return .{ .words = .{ 0x2000_0000 | g << 24 | status << 20 | ch << 16 | a << 8 | b, 0, 0, 0 } };
}

// --- tests -----------------------------------------------------------------

fn asLine(m: Message, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try write(m, &w);
    return w.buffered();
}

test "a controller's knob, as MIDI 1.0 packets arrive (UMP type 2)" {
    const p: Packet = .{ .words = .{ 0x20B3_0740, 0, 0, 0 } }; // cc 7 = 64 on channel 4
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("{\"topic\":\"midi\",\"type\":\"cc\",\"channel\":4,\"control\":7,\"value\":64}", try asLine(decode(p).?, &buf));
}

test "every message goes out and comes back the same" {
    const lines = [_][]const u8{
        "{\"topic\":\"midi\",\"type\":\"note_on\",\"channel\":1,\"note\":60,\"velocity\":100}",
        "{\"topic\":\"midi\",\"type\":\"note_off\",\"channel\":16,\"note\":127,\"velocity\":0}",
        "{\"topic\":\"midi\",\"type\":\"poly_pressure\",\"channel\":2,\"note\":1,\"value\":5}",
        "{\"topic\":\"midi\",\"type\":\"cc\",\"channel\":3,\"control\":74,\"value\":127}",
        "{\"topic\":\"midi\",\"type\":\"program\",\"channel\":1,\"value\":9}",
        "{\"topic\":\"midi\",\"type\":\"pressure\",\"channel\":1,\"value\":0}",
        "{\"topic\":\"midi\",\"type\":\"pitch_bend\",\"channel\":1,\"value\":-8192}",
        "{\"topic\":\"midi\",\"type\":\"pitch_bend\",\"channel\":1,\"value\":8191}",
        "{\"topic\":\"midi\",\"type\":\"clock\"}",
        "{\"topic\":\"midi\",\"type\":\"stop\"}",
    };
    var buf: [128]u8 = undefined;
    for (lines) |l| try std.testing.expectEqualStrings(l, try asLine(decode(encode(try parse(l), 0)).?, &buf));
}

test "MIDI 2.0 values are scaled to MIDI 1.0's" {
    const cc = @import("ump.zig").controlChange(0, 0, 1, 0xFFFF_FFFF);
    try std.testing.expectEqual(127, decode(cc).?.value.?);
    const on = @import("ump.zig").noteOn(0, 9, 36, 0x8000);
    try std.testing.expectEqual(64, decode(on).?.velocity.?);
    try std.testing.expectEqual(10, decode(on).?.channel.?);
}

test "a note on at velocity 0 is a note off; others' lines are not MIDI" {
    const p: Packet = .{ .words = .{ 0x2090_3C00, 0, 0, 0 } };
    try std.testing.expectEqual(Type.note_off, decode(p).?.type);
    try std.testing.expectError(error.NotMidi, parse("{\"topic\":\"command\",\"text\":\"lights on\"}"));
    try std.testing.expectError(error.NotMidi, parse("not json"));
    try std.testing.expectError(error.Invalid, parse("{\"topic\":\"midi\",\"type\":\"cc\",\"channel\":0,\"control\":1,\"value\":1}"));
    try std.testing.expectError(error.Invalid, parse("{\"topic\":\"midi\",\"type\":\"cc\",\"channel\":1,\"control\":1,\"value\":128}"));
    try std.testing.expectError(error.Invalid, parse("{\"topic\":\"midi\",\"type\":\"wobble\"}"));
}
