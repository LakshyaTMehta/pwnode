//! Reads a MIDI input port's stream on the app's thread, packet by packet.
//! Holds the stream until `deinit`, so the port may be removed meanwhile:
//! `next` then hands out what is left and returns error.Closed.

const std = @import("std");
const Stream = @import("Stream.zig");
const Ring = @import("Ring.zig");
const Packet = @import("ump.zig").Packet;

const Reader = @This();

const poll_ms = 2;

stream: *Stream,
cursor: Ring.Cursor,

pub fn init(stream: *Stream) Reader {
    stream.retain();
    return .{ .stream = stream, .cursor = stream.ring.cursor() };
}

pub fn deinit(r: *Reader) void {
    r.stream.release();
    r.* = undefined;
}

/// Packets lost since the start: this reader fell behind.
pub fn lost(r: *const Reader) u64 {
    return r.cursor.lost;
}

/// The next packet; null after `timeout_ms` with none. error.Closed: the port is gone.
pub fn next(r: *Reader, io: std.Io, timeout_ms: u32) !?Packet {
    var waited: u32 = 0;
    while (true) {
        if (r.cursor.take(&r.stream.ring)) |p| return p;
        if (r.stream.isClosed()) return error.Closed;
        if (waited >= timeout_ms) return null;
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
        waited += poll_ms;
    }
}
