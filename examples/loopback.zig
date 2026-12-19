//! loopback [SECONDS]: a live test of audio ports.
//!
//! Node "pwnode-test" with
//!   in    audio in: copied to `out` by a thread (Reader -> Writer)
//!   out   audio out
//!   back  audio in: link out -> back to hear the copy come round
//! and, all the while, a port "churn" added and removed every 50 ms with a
//! reader thread blocked on it, which must end with error.Closed each time.
//! Prints levels once a second. Debug builds report leaks at exit.
//! Run by spikes/loopback.sh, which makes the links.

const std = @import("std");
const pw = @import("pwnode");

var rms_in: std.atomic.Value(u32) = .init(0);
var rms_back: std.atomic.Value(u32) = .init(0);
var running: std.atomic.Value(bool) = .init(true);

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 8;

    const node = try pw.Node.start(gpa, .{ .name = "pwnode-test", .debug_env = "PWNODE_DEBUG" });
    const in = try node.audioIn("in", .{});
    const out = try node.audioOut("out", .{});
    const back = try node.audioIn("back", .{});
    std.debug.print("ready\n", .{});

    const copier = try std.Thread.spawn(.{}, copy, .{ io, gpa, in, out });
    const meter = try std.Thread.spawn(.{}, measure, .{ io, gpa, back, &rms_back });

    var churns: u32 = 0;
    var ticks: u32 = 0;
    while (ticks < seconds * 20) : (ticks += 1) {
        try churn(io, gpa, node);
        churns += 1;
        if (ticks % 20 == 19) std.debug.print("in {d:.4}  back {d:.4}  out underruns {d}  churned {d}\n", .{
            level(&rms_in), level(&rms_back), out.underrunCount(), churns,
        });
    }

    running.store(false, .release);
    node.remove(back); // the meter is blocked on it: it gets error.Closed
    meter.join();
    copier.join();
    node.stop();
    std.debug.print("done\n", .{});
}

/// Adds a port, blocks a reader on it, removes the port: the reader must end.
fn churn(io: std.Io, gpa: std.mem.Allocator, node: *pw.Node) !void {
    const s = try node.audioIn("churn", .{ .seconds = 0.5 });
    var r: pw.audio.Reader = .init(s, .{ .chunk = 256 });
    const t = try std.Thread.spawn(.{}, readUntilClosed, .{ io, gpa, &r });
    try io.sleep(.fromMilliseconds(50), .awake);
    node.remove(s);
    t.join();
    r.deinit(gpa); // the last holder: frees the stream
}

fn readUntilClosed(io: std.Io, gpa: std.mem.Allocator, r: *pw.audio.Reader) void {
    var buf: [256]f32 = undefined;
    while (true) {
        _ = r.next(io, gpa, &buf, 10_000) catch |e| {
            if (e != error.Closed) std.debug.print("churn reader: {t}\n", .{e});
            return;
        };
    }
}

fn copy(io: std.Io, gpa: std.mem.Allocator, in: *pw.audio.Stream, out: *pw.audio.Stream) void {
    var r: pw.audio.Reader = .init(in, .{ .chunk = 480 });
    defer r.deinit(gpa);
    var w: pw.audio.Writer = .init(out, 48_000);
    defer w.deinit(gpa);
    var buf: [480]f32 = undefined;
    while (running.load(.acquire)) {
        const got = r.next(io, gpa, &buf, 200) catch return;
        if (!got) continue;
        store(&rms_in, &buf);
        w.write(io, gpa, &buf) catch return;
    }
}

fn measure(io: std.Io, gpa: std.mem.Allocator, s: *pw.audio.Stream, into: *std.atomic.Value(u32)) void {
    var r: pw.audio.Reader = .init(s, .{ .chunk = 480 });
    defer r.deinit(gpa);
    var buf: [480]f32 = undefined;
    while (true) {
        const got = r.next(io, gpa, &buf, 200) catch return; // Closed: done
        if (got) store(into, &buf);
    }
}

fn store(into: *std.atomic.Value(u32), samples: []const f32) void {
    var sum: f32 = 0;
    for (samples) |x| sum += x * x;
    into.store(@bitCast(@sqrt(sum / @as(f32, @floatFromInt(samples.len)))), .monotonic);
}

fn level(v: *std.atomic.Value(u32)) f32 {
    return @bitCast(v.load(.monotonic));
}
