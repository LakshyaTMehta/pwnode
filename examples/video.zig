//! Live test: a video node with one input; link a camera to it
//! (`pw-link cam-v15:capture_1 pwnode-video:input`). For SECONDS it reads
//! frames, newest first or every one in order, and prints how many came,
//! their format and size, and the average colour of the last.
//!
//!     zig build video -- [SECONDS] [next|latest]

const std = @import("std");
const pw = @import("pwnode");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 10;
    const in_order = args.len > 2 and std.mem.eql(u8, args[2], "next");
    const gpa = std.heap.smp_allocator;

    const node = try pw.Node.start(gpa, .{ .name = "pwnode-video", .media_type = "Video", .media_class = "Stream/Input/Video", .debug_env = "PWNODE_DEBUG" });
    defer node.stop();
    const cam = try node.videoIn("input", .{});
    var r: pw.video.Reader = .init(cam);
    defer r.deinit();
    std.debug.print("pwnode-video:input waiting {d} s ({s})\n", .{ seconds, if (in_order) "every frame" else "newest" });

    var rgb: std.ArrayList(u8) = .empty;
    defer rgb.deinit(gpa);
    var got: u32 = 0;
    var skipped: u64 = 0;
    var last_seq: u64 = 0;
    var last: ?pw.video.Frame = null;
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    while (std.Io.Clock.awake.now(io).nanoseconds - start < @as(i96, seconds) * std.time.ns_per_s) {
        const f = (if (in_order) try r.next(io, 500) else try r.latest(io, 500)) orelse continue;
        if (last_seq != 0) skipped += f.seq - last_seq - 1;
        last_seq = f.seq;
        got += 1;
        last = f;
        try rgb.resize(gpa, @as(usize, f.width) * f.height * 3);
        if (!f.toRgb(rgb.items)) std.debug.print("frame {d}: can't convert\n", .{f.seq});
    }
    const f = last orelse return std.debug.print("no frames\n", .{});
    var sum: [3]u64 = @splat(0);
    for (0..rgb.items.len / 3) |i| for (0..3) |k| {
        sum[k] += rgb.items[i * 3 + k];
    };
    const px = rgb.items.len / 3;
    std.debug.print("{d} frames in {d} s ({d} skipped, {d} dropped by the port); last: {t} {d}x{d} in {d} block(s), average RGB {d} {d} {d}\n", .{
        got, seconds, skipped, cam.dropped(), f.format, f.width, f.height, f.n_blocks, sum[0] / px, sum[1] / px, sum[2] / px,
    });
}
