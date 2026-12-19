//! MIDI 2.0 ports: control ports carrying Universal MIDI Packets (UMP).
//! PipeWire converts for peers that speak MIDI 1.0 (ALSA, RTP-MIDI).
//!
//!   const out = try node.midiOut("command", .{});
//!   try midi.Json.send(out, .{}, "{\"text\":\"lights on\"}");
//!   try out.send(midi.ump.noteOn(0, 0, 60, 0xFFFF));
//!
//!   const in = try node.midiIn("control", .{});
//!   var lines: midi.Json.Reader = .init(in, &buf);
//!   while (try lines.next(io, 1000)) |line| { ... }

const std = @import("std");

pub const ump = @import("midi/ump.zig");
pub const sysex = @import("midi/sysex.zig");
pub const Stream = @import("midi/Stream.zig");
pub const Reader = @import("midi/Reader.zig");
pub const Packet = ump.Packet;
pub const Options = Stream.Options;

/// JSON lines (or any bytes) over a MIDI port, as our SysEx.
pub const Json = struct {
    pub const Options = struct {
        kind: sysex.Kind = .sysex7,
        group: u4 = 0,
    };

    /// Sends one line on an output port. error.NotAscii: sysex7 needs \u
    /// escapes for non-ASCII; error.Closed: the port is gone.
    pub fn send(stream: *Stream, opts: Json.Options, line: []const u8) !void {
        var e = try sysex.Encoder.init(opts.kind, opts.group, line);
        while (e.next()) |p| try stream.send(p);
    }

    /// Lines from an input port; other packets are skipped.
    pub const Reader = struct {
        packets: midi_reader,
        assembler: sysex.Assembler,

        const midi_reader = @import("midi/Reader.zig");

        /// `buf` holds one line: longer lines are dropped.
        pub fn init(stream: *Stream, buf: []u8) Json.Reader {
            return .{ .packets = .init(stream), .assembler = .init(buf) };
        }

        pub fn deinit(r: *Json.Reader) void {
            r.packets.deinit();
        }

        /// The next whole line, valid until the next call; null after
        /// `timeout_ms` with none. error.Closed: the port is gone.
        pub fn next(r: *Json.Reader, io: std.Io, timeout_ms: u32) !?[]const u8 {
            while (try r.packets.next(io, timeout_ms)) |p| {
                if (r.assembler.feed(&p)) |line| return line;
            }
            return null;
        }
    };
};
