//! pwnode-level [NAME] [SECONDS]: prints the level (RMS, dBFS) of what is
//! linked to "<NAME>:in" (default pwnode-level) twice a second, for SECONDS
//! (default: until ^C). "-" = nothing came.

const std = @import("std");
const pw = @import("pwnode");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const name: [:0]const u8 = if (args.len > 1) args[1] else "pwnode-level";
    const seconds = if (args.len > 2) try std.fmt.parseInt(u32, args[2], 10) else std.math.maxInt(u32) / 4;

    const node = try pw.Node.start(gpa, .{ .name = name, .debug_env = "PWNODE_DEBUG" });
    defer node.stop();
    var r: pw.audio.Reader = .init(try node.audioIn("in", .{}), .{});
    defer r.deinit(gpa);
    std.debug.print("level of {s}:in\n", .{name});

    var buf: [48_000]f32 = undefined;
    var ticks: u32 = 0;
    while (ticks < seconds * 2) : (ticks += 1) {
        try io.sleep(.fromMilliseconds(500), .awake);
        const n = try r.latest(&buf);
        if (n == 0) {
            std.debug.print("-\n", .{});
            continue;
        }
        var sum: f64 = 0;
        for (buf[0..n]) |x| sum += x * x;
        const rms = @sqrt(sum / @as(f64, @floatFromInt(n)));
        std.debug.print("{d:.1} dBFS\n", .{20 * @log10(@max(rms, 1e-9))});
    }
}
