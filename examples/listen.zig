//! pwnode-listen [NAME]: prints each JSON line (our SysEx, or a note, knob, ...
//! as {"topic":"midi",...}: midi.Lines) that arrives on a
//! MIDI input, until ^C. The node is NAME (default "pwnode-listen") with one
//! input, "<NAME>:in"; link a MIDI output to it, e.g.
//!   pw-link commander:command pwnode-listen:in

const std = @import("std");
const pw = @import("pwnode");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const name: [:0]const u8 = if (args.len > 1) args[1] else "pwnode-listen";

    const node = try pw.Node.start(gpa, .{ .name = name, .debug_env = "PWNODE_DEBUG" });
    defer node.stop();
    const in = try node.midiIn("in", .{});
    var buf: [64 * 1024]u8 = undefined;
    var lines: pw.midi.Lines = .init(in, &buf);
    defer lines.deinit();
    std.debug.print("listening on {s}:in\n", .{name});

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
    while (true) {
        const line = try lines.next(io, 1000) orelse continue;
        try out.interface.print("{s}\n", .{line});
        try out.interface.flush();
    }
}
