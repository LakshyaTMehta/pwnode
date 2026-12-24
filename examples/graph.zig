//! pwnode-graph: the whole graph through pw.Graph, as a live test.
//!   pwnode-graph                          every node: state, ports, what each is linked to
//!   pwnode-graph watch                    a line per change: nodes and links that came or went
//!   pwnode-graph link NODE:PORT NODE:PORT     output to input (lingers)
//!   pwnode-graph unlink NODE:PORT NODE:PORT

const std = @import("std");
const pw = @import("pwnode");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cmd = if (args.len > 1) args[1] else "list";

    var out_buf: [16 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buf);
    const w = &out.interface;
    defer w.flush() catch {};

    if (std.mem.eql(u8, cmd, "list")) {
        const g = try pw.Graph.start(.{});
        defer g.stop();
        var s = try g.snapshot(gpa);
        defer s.deinit();
        try list(w, s);
    } else if (std.mem.eql(u8, cmd, "watch")) {
        try watch(gpa, io, w);
    } else if ((std.mem.eql(u8, cmd, "link") or std.mem.eql(u8, cmd, "unlink")) and args.len == 4) {
        const g = try pw.Graph.start(.{});
        defer g.stop();
        var s = try g.snapshot(gpa);
        defer s.deinit();
        const from = s.findPort(nodeOf(args[2]), portOf(args[2]), .out) orelse return fail(w, "no output port", args[2]);
        const to = s.findPort(nodeOf(args[3]), portOf(args[3]), .in) orelse return fail(w, "no input port", args[3]);
        if (std.mem.eql(u8, cmd, "link")) {
            const id = g.link(from, to, .{}) catch |e| return fail(w, @errorName(e), args[2]);
            try w.print("linked {s} -> {s}: link {d}\n", .{ args[2], args[3], id });
        } else {
            const id = linkBetween(s, from.port, to.port) orelse return fail(w, "not linked", args[2]);
            try g.unlink(id);
            try w.print("unlinked {s} -> {s} (link {d})\n", .{ args[2], args[3], id });
        }
    } else {
        try w.writeAll("usage: pwnode-graph [list | watch | link NODE:PORT NODE:PORT | unlink NODE:PORT NODE:PORT]\n");
    }
}

fn fail(w: *std.Io.Writer, why: []const u8, what: []const u8) !void {
    try w.print("{s}: {s}\n", .{ what, why });
    try w.flush();
    std.process.exit(1);
}

// "cam-esp:capture_1": node names may hold ':' themselves, port names don't
fn nodeOf(s: []const u8) []const u8 {
    return s[0 .. std.mem.lastIndexOfScalar(u8, s, ':') orelse s.len];
}
fn portOf(s: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, s, ':') orelse return "";
    return s[i + 1 ..];
}

fn linkBetween(s: pw.Graph.Snapshot, out_port: u32, in_port: u32) ?u32 {
    for (s.objects) |o| {
        if (o.kind == .link and o.int("link.output.port") == out_port and o.int("link.input.port") == in_port) return o.id;
    }
    return null;
}

// "node:port" of port `id`
fn portName(s: pw.Graph.Snapshot, id: u32, buf: []u8) []const u8 {
    const p = s.byId(id) orelse return "?";
    const n = s.byId(p.int("node.id") orelse 0) orelse return "?";
    return std.fmt.bufPrint(buf, "{s}:{s}", .{ n.get("node.name") orelse "?", p.get("port.name") orelse "?" }) catch "?";
}

fn list(w: *std.Io.Writer, s: pw.Graph.Snapshot) !void {
    var buf: [256]u8 = undefined;
    for (s.objects) |n| {
        if (n.kind != .node) continue;
        const hand = std.mem.eql(u8, n.get("node.autoconnect") orelse "", "false");
        try w.print("{s} [{s}]{s}\n", .{ n.get("node.name") orelse "?", n.get("pwn.state") orelse "?", if (hand) " by hand" else "" });
        for (s.objects) |p| {
            if (p.kind != .port or p.int("node.id") != n.id) continue;
            const out = std.mem.eql(u8, p.get("port.direction") orelse "", "out");
            try w.print("  {s} {s}\n", .{ if (out) "->" else "<-", p.get("port.name") orelse "?" });
            for (s.objects) |l| {
                if (l.kind != .link) continue;
                const mine = if (out) l.int("link.output.port") else l.int("link.input.port");
                if (mine != p.id) continue;
                const other = (if (out) l.int("link.input.port") else l.int("link.output.port")) orelse 0;
                try w.print("       {s} {s} ({s})\n", .{ if (out) "to" else "from", portName(s, other, &buf), l.get("pwn.state") orelse "?" });
            }
        }
    }
}

const Watch = struct {
    changed: std.atomic.Value(bool) = .init(false),
    fn mark(ctx: *anyopaque) void {
        const self: *Watch = @ptrCast(@alignCast(ctx));
        self.changed.store(true, .release);
    }
};

// Each change (debounced 200 ms): the nodes and links that came or went
fn watch(gpa: std.mem.Allocator, io: std.Io, w: *std.Io.Writer) !void {
    var state: Watch = .{};
    const g = try pw.Graph.start(.{ .on_change = .{ .ctx = &state, .f = Watch.mark } });
    defer g.stop();
    var before = try g.snapshot(gpa);
    defer before.deinit();
    try w.print("watching: {d} objects\n", .{before.objects.len});
    try w.flush();
    while (g.connected()) {
        try io.sleep(.fromMilliseconds(200), .awake);
        if (!state.changed.swap(false, .acq_rel)) continue;
        const now = try g.snapshot(gpa);
        try diff(w, now, before, "+");
        try diff(w, before, now, "-");
        try w.flush();
        before.deinit();
        before = now;
    }
    try w.writeAll("the daemon went away\n");
}

// What `a` has that `b` hasn't (nodes and links, by id)
fn diff(w: *std.Io.Writer, a: pw.Graph.Snapshot, b: pw.Graph.Snapshot, sign: []const u8) !void {
    var buf1: [256]u8 = undefined;
    var buf2: [256]u8 = undefined;
    for (a.objects) |o| {
        if (o.kind == .port or b.byId(o.id) != null) continue;
        switch (o.kind) {
            .node => try w.print("{s} node {s}\n", .{ sign, o.get("node.name") orelse "?" }),
            .link => try w.print("{s} link {s} -> {s}\n", .{
                sign,
                portName(a, o.int("link.output.port") orelse 0, &buf1),
                portName(a, o.int("link.input.port") orelse 0, &buf2),
            }),
            .port => {},
        }
    }
}
