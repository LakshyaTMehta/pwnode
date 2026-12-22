//! pwnode-send [NAME]: sends each line read from stdin out of a MIDI output,
//! "<NAME>:out" (default pwnode-send), as midi.Lines does: a
//! {"topic":"midi","type":...} line as that MIDI message, any other line as
//! our SysEx. Link it first, e.g.
//!   pw-link pwnode-send:out pwnode-listen:in
//!   echo '{"topic":"midi","type":"cc","channel":1,"control":7,"value":64}' | pwnode-send

const std = @import("std");
const pw = @import("pwnode");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const name: [:0]const u8 = if (args.len > 1) args[1] else "pwnode-send";

    const node = try pw.Node.start(gpa, .{ .name = name, .debug_env = "PWNODE_DEBUG" });
    defer node.stop();
    const out = try node.midiOut("out", .{});

    var in_buf: [64 * 1024]u8 = undefined;
    var in = std.Io.File.stdin().reader(io, &in_buf);
    while (true) {
        const line = (in.interface.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => {
                std.log.warn("line too long: skipped", .{});
                _ = try in.interface.discardDelimiterInclusive('\n');
                continue;
            },
            else => return e,
        }) orelse break;
        if (line.len == 0) continue;
        pw.midi.Lines.send(out, .{}, line) catch |e| std.log.warn("{t}: {s}", .{ e, line });
    }
    try io.sleep(.fromMilliseconds(200), .awake); // the last packets leave at the next cycles
}
