//! midi [SECONDS]: a live test of MIDI 2.0 ports.
//!
//! Node "pwnode-midi" with
//!   out     sends, every 250 ms: a MIDI 2.0 note on, a controller, a JSON line
//!           as SysEx7 and one as SysEx8 (with UTF-8 in it)
//!   direct  link out -> direct: pure UMP between our ports
//!   thru    link out -> ALSA "Midi Through" -> thru: a trip through MIDI 1.0
//! Prints what each input got. Run by spikes/midi.sh, which makes the links.

const std = @import("std");
const pw = @import("pwnode");

var running: std.atomic.Value(bool) = .init(true);

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 4;

    const node = try pw.Node.start(gpa, .{ .name = "pwnode-midi", .debug_env = "PWNODE_DEBUG" });
    const out = try node.midiOut("out", .{});
    const direct = try node.midiIn("direct", .{});
    const thru = try node.midiIn("thru", .{});
    std.debug.print("ready\n", .{});
    try io.sleep(.fromMilliseconds(1500), .awake); // the script links meanwhile

    const t1 = try std.Thread.spawn(.{}, listen, .{ io, "direct", direct });
    const t2 = try std.Thread.spawn(.{}, listen, .{ io, "thru", thru });

    var i: u32 = 0;
    while (i < seconds * 4) : (i += 1) {
        try out.send(pw.midi.ump.noteOn(0, 0, 60, 0x8000));
        try out.send(pw.midi.ump.controlChange(0, 0, 7, 0x1234_5678));
        var buf: [96]u8 = undefined;
        try pw.midi.Json.send(out, .{ .kind = .sysex7 }, try std.fmt.bufPrint(&buf, "{{\"n\":{d},\"kind\":\"sysex7\",\"text\":\"lights on\"}}", .{i}));
        try pw.midi.Json.send(out, .{ .kind = .sysex8 }, try std.fmt.bufPrint(&buf, "{{\"n\":{d},\"kind\":\"sysex8\",\"text\":\"caf\u{e9} \u{2713}\"}}", .{i}));
        try io.sleep(.fromMilliseconds(250), .awake);
    }
    try io.sleep(.fromMilliseconds(300), .awake);
    running.store(false, .release);
    t1.join();
    t2.join();
    node.stop();
}

fn listen(io: std.Io, name: []const u8, s: *pw.midi.Stream) void {
    var r: pw.midi.Reader = .init(s);
    defer r.deinit();
    var buf: [256]u8 = undefined;
    var a: pw.midi.sysex.Assembler = .init(&buf);
    var types: [16]u32 = @splat(0);
    var lines: u32 = 0;
    var notes: u32 = 0;
    while (running.load(.acquire)) {
        const p = (r.next(io, 100) catch break) orelse continue;
        types[@intFromEnum(p.messageType())] += 1;
        if (p.status() == 0x9 and (p.messageType() == .midi2 or p.messageType() == .midi1)) {
            notes += 1;
            if (notes == 1) std.debug.print("{s}: first note: {x:0>8} {x:0>8}\n", .{ name, p.words[0], p.words[1] });
        }
        if (a.feed(&p)) |line| {
            lines += 1;
            if (lines <= 2) std.debug.print("{s}: line: {s}\n", .{ name, line });
        }
    }
    std.debug.print("{s}: {d} lines, {d} notes, lost {d}; packets by type:", .{ name, lines, notes, r.lost() });
    for (types, 0..) |n, t| if (n > 0) std.debug.print(" 0x{x}={d}", .{ t, n });
    std.debug.print("\n", .{});
}
