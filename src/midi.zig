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

    /// An output many threads send whole lines to: a stream takes one
    /// writer, and one line's SysEx packets must not interleave with
    /// another's, so one line at a time. As a callback (`mirror`) it fits
    /// livefs's Bus.mirror: every line a service publishes goes out as MIDI.
    pub const Locked = struct {
        out: *Stream,
        opts: Json.Options = .{},
        mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,

        pub fn send(l: *Locked, line: []const u8) void {
            _ = std.c.pthread_mutex_lock(&l.mutex);
            defer _ = std.c.pthread_mutex_unlock(&l.mutex);
            Json.send(l.out, l.opts, line) catch |e| std.log.scoped(.pwnode).warn("MIDI out: {t}", .{e});
        }

        /// `ctx`: a *Locked.
        pub fn mirror(ctx: *anyopaque, line: []const u8) void {
            const l: *Locked = @ptrCast(@alignCast(ctx));
            l.send(line);
        }
    };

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
