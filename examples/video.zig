//! Live test: a video node with one input; link a camera to it
//! (`pw-link cam-v15:capture_1 pwnode-video:input`). For SECONDS it reads
//! frames, newest first or every one in order, and prints how many came,
//! their format and size, and the average colour of the last.
//!
//! With HZ it drives its graph at HZ cycles a second (as cam-hub does), and it
//! prints who is linked to its input whenever links change.
//!
//!     zig build video -- [SECONDS] [next|latest] [HZ]|latest]

const std = @import("std");
const pw = @import("pwnode");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 10;
    const in_order = args.len > 2 and std.mem.eql(u8, args[2], "next");
    const hz = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 0;
    const gpa = std.heap.smp_allocator;

    var changes = std.atomic.Value(u32).init(0);
    const node = try pw.Node.start(gpa, .{
        .name = "pwnode-video",
        .media_type = "Video",
        .media_class = "Stream/Input/Video",
        .debug_env = "PWNODE_DEBUG",
        .driver_hz = hz,
        .track_links = true,
        .on_links = .{ .ctx = &changes, .f = struct {
            fn f(ctx: *anyopaque) void {
                _ = @as(*std.atomic.Value(u32), @ptrCast(@alignCast(ctx))).fetchAdd(1, .monotonic);
            }
        }.f },
    });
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
    var name_buf: [64]u8 = undefined;
    std.debug.print("links changed {d} times; input linked from: {s}\n", .{ changes.load(.monotonic), node.peer("input", &name_buf) orelse "(nothing)" });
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
