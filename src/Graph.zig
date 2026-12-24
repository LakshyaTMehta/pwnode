//! The whole PipeWire graph: every node, port and link, with their
//! properties, and links made and removed. Not a node: its own connection to
//! the daemon, for a patchbay or a manager (src/pw/graph.c).
//!
//!   const g = try Graph.start(.{ .on_change = .{ .ctx = &me, .f = Me.changed } });
//!   defer g.stop();
//!   var snap = try g.snapshot(gpa);              // a copy: read it at leisure
//!   defer snap.deinit();
//!   const out = snap.findPort("cam-esp", "capture_1", .out).?;
//!   const in = snap.findPort("watcher-esp", "input", .in).?;
//!   _ = try g.link(out, in, .{});                // lingers: outlives us
//!   try g.unlink(link_id);
//!
//! Nodes and links carry their state as the extra properties pwn.state
//! (a node's "running", "suspended", "idle", "error"; a link's "active",
//! "paused", "error", ...) and pwn.error.

const std = @import("std");
const c = @import("c");

const Graph = @This();

handle: *c.pwn_graph,
callback: ?*Callback,

pub const Options = struct {
    /// The daemon's socket name (PIPEWIRE_REMOTE); null: the default.
    remote: ?[:0]const u8 = null,
    /// Called on the graph's thread whenever an object comes, goes or changes
    /// state. Often in bursts (a node brings its ports one by one): debounce.
    /// Must not call back into the graph; signal another thread instead.
    on_change: ?Callback = null,
};

pub const Callback = struct { ctx: *anyopaque, f: *const fn (*anyopaque) void };

pub const Kind = enum(c_int) { node = c.PWN_GRAPH_NODE, port = c.PWN_GRAPH_PORT, link = c.PWN_GRAPH_LINK };

pub const Direction = enum { in, out };

pub const Prop = struct { key: []const u8, value: []const u8 };

pub const Object = struct {
    kind: Kind,
    id: u32,
    props: []const Prop,

    pub fn get(o: Object, key: []const u8) ?[]const u8 {
        for (o.props) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
        return null;
    }

    /// A numeric property (node.id, link.output.port, ...)
    pub fn int(o: Object, key: []const u8) ?u32 {
        return std.fmt.parseInt(u32, o.get(key) orelse return null, 10) catch null;
    }
};

/// A port to link, by ids: its node's and its own
pub const PortRef = struct { node: u32, port: u32 };

/// The graph as it was, copied: valid until deinit, whatever happens meanwhile.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    objects: []const Object,

    pub fn deinit(s: *Snapshot) void {
        s.arena.deinit();
    }

    pub fn byId(s: Snapshot, id: u32) ?Object {
        for (s.objects) |o| if (o.id == id) return o;
        return null;
    }

    /// The node named `name` (node.name); the first, if several share it.
    pub fn findNode(s: Snapshot, name: []const u8) ?Object {
        for (s.objects) |o| {
            if (o.kind == .node and std.mem.eql(u8, o.get("node.name") orelse "", name)) return o;
        }
        return null;
    }

    /// Port `port` (port.name) going `dir` on the node named `node`.
    pub fn findPort(s: Snapshot, node: []const u8, port: []const u8, dir: Direction) ?PortRef {
        for (s.objects) |n| {
            if (n.kind != .node or !std.mem.eql(u8, n.get("node.name") orelse "", node)) continue;
            for (s.objects) |p| {
                if (p.kind != .port or p.int("node.id") != n.id) continue;
                if (!std.mem.eql(u8, p.get("port.name") orelse "", port)) continue;
                if (!std.mem.eql(u8, p.get("port.direction") orelse "", @tagName(dir))) continue;
                return .{ .node = n.id, .port = p.id };
            }
        }
        return null;
    }
};

/// Connects and reads the graph through once: the first snapshot is complete.
pub fn start(o: Options) error{ GraphFailed, OutOfMemory }!Graph {
    // the callback's context must stay put for the graph's life: on the heap
    const cb: ?*Callback = if (o.on_change) |v| blk: {
        const p = try std.heap.c_allocator.create(Callback);
        p.* = v;
        break :blk p;
    } else null;
    const h = c.pwn_graph_start(if (o.remote) |r| r.ptr else null, if (cb != null) &onChange else null, cb) orelse {
        if (cb) |p| std.heap.c_allocator.destroy(p);
        return error.GraphFailed;
    };
    return .{ .handle = h, .callback = cb };
}

pub fn stop(g: Graph) void {
    c.pwn_graph_stop(g.handle);
    if (g.callback) |p| std.heap.c_allocator.destroy(p);
}

fn onChange(user: ?*anyopaque) callconv(.c) void {
    const cb: *Callback = @ptrCast(@alignCast(user.?));
    cb.f(cb.ctx);
}

/// False once the daemon went away (it restarted): stop, then start again.
pub fn connected(g: Graph) bool {
    return c.pwn_graph_connected(g.handle) != 0;
}

const Collect = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(Object) = .empty,
    failed: bool = false,

    fn visit(user: ?*anyopaque, kind: c_int, id: u32, n: usize, keys: [*c]const [*c]const u8, values: [*c]const [*c]const u8) callconv(.c) void {
        const self: *Collect = @ptrCast(@alignCast(user.?));
        if (self.failed) return;
        self.add(kind, id, n, keys, values) catch {
            self.failed = true;
        };
    }

    fn add(self: *Collect, kind: c_int, id: u32, n: usize, keys: [*c]const [*c]const u8, values: [*c]const [*c]const u8) !void {
        const props = try self.arena.alloc(Prop, n);
        for (props, 0..) |*p, i| p.* = .{
            .key = try self.arena.dupe(u8, std.mem.span(keys[i])),
            .value = try self.arena.dupe(u8, std.mem.span(values[i])),
        };
        try self.list.append(self.arena, .{ .kind = @enumFromInt(kind), .id = id, .props = props });
    }
};

/// Every object as it is now, copied (the graph's lock is held only meanwhile).
pub fn snapshot(g: Graph, gpa: std.mem.Allocator) error{OutOfMemory}!Snapshot {
    var s: Snapshot = .{ .arena = .init(gpa), .objects = &.{} };
    errdefer s.arena.deinit();
    var col: Collect = .{ .arena = s.arena.allocator() };
    c.pwn_graph_visit(g.handle, Collect.visit, &col);
    if (col.failed) return error.OutOfMemory;
    s.objects = col.list.items;
    return s;
}

pub const LinkOptions = struct {
    /// The link outlives this connection (a patchbay's links stay when it
    /// quits); else it goes with the graph's stop.
    linger: bool = true,
};

pub const LinkError = error{ AlreadyLinked, NoSuchPort, Timeout, Disconnected, LinkFailed };

/// Links output port `out` to input port `in`; the new link's id.
pub fn link(g: Graph, out: PortRef, in: PortRef, o: LinkOptions) LinkError!u32 {
    const res = c.pwn_graph_link(g.handle, out.node, out.port, in.node, in.port, @intFromBool(o.linger));
    if (res >= 0) return @intCast(res);
    return switch (@as(std.posix.E, @enumFromInt(-res))) {
        .EXIST => error.AlreadyLinked,
        .NOENT, .INVAL => error.NoSuchPort,
        .TIMEDOUT => error.Timeout,
        .PIPE => error.Disconnected,
        else => error.LinkFailed,
    };
}

/// Asks the daemon to remove link `id`; gone once on_change reports it.
pub fn unlink(g: Graph, id: u32) error{Disconnected}!void {
    if (c.pwn_graph_destroy(g.handle, id) < 0) return error.Disconnected;
}
