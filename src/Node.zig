//! A PipeWire node whose ports come and go while it runs. Each port is a
//! stream on the heap; PipeWire's thread (src/pw/node.c) moves data between
//! the port and its stream once per graph cycle.
//!
//!   const node = try Node.start(gpa, .{ .name = "commander" });
//!   defer node.stop();
//!   const mic = try node.audioIn("mic", .{});      // "commander:mic", unlinked
//!   const cmd = try node.midiOut("command", .{});
//!   ...
//!   node.remove(mic);                               // readers get error.Closed
//!
//! Ports are added, removed and the node stopped from one thread (the app's
//! control thread); readers and writers may be on any others.
//!
//! Freeing, carefully:
//!   1. `remove` closes the stream (readers wake and give up),
//!   2. node.c unpublishes the port and waits out a cycle in progress, then
//!      removes it from PipeWire,
//!   3. the node lets go of the stream; the last holder frees it.
//! If step 2 can't confirm the realtime thread is done (a cycle stuck >1 s),
//! the stream is leaked on purpose, never freed under the realtime thread.

const std = @import("std");
const c = @import("c");
const audio = @import("audio.zig");
const midi = @import("midi.zig");
const video = @import("video.zig");

const Node = @This();

const log = std.log.scoped(.pwnode);

pub const Options = struct {
    /// node.name; also the thread's name and the ports' prefix ("commander:mic").
    name: [:0]const u8,
    description: ?[:0]const u8 = null,
    /// When this environment variable is set, node.c logs state changes and
    /// ports coming and going (e.g. "COMMANDER_DEBUG").
    debug_env: ?[:0]const u8 = null,
    /// e.g. "Audio/Source": apps (and wpctl) then see the node as a microphone.
    media_class: ?[:0]const u8 = null,
    /// A volume and mute (wpctl, pavucontrol, apps' sliders: the node's Props)
    /// scaling every audio output. Audio only: MIDI and video pass as they are.
    volume: bool = false,
    /// "Video": a video node (media.type Video, category Capture, role Camera);
    /// else an audio filter. A node is one graph with one clock: cameras that
    /// must not stall each other each get their own node.
    media_type: ?[:0]const u8 = null,
    /// 0: follows whatever graph its links put it in. Else it drives that
    /// graph at this many cycles a second: each cycle every video input takes
    /// its newest frame (many cameras on one node, none clocking the others).
    driver_hz: u32 = 0,
    /// Follow who is linked to the ports: `peer` and `on_links` (PipeWire's
    /// registry, ~200 KB of tables; off unless asked for).
    track_links: bool = false,
    /// Called (PipeWire's main loop thread) when a link into or out of the
    /// node comes or goes; needs track_links. May call `peer`.
    on_links: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null,
};

/// A port's stream, whatever its kind.
const Port = union(enum) {
    audio: *audio.Stream,
    midi: *midi.Stream,
    video: *video.Stream,

    fn id(p: Port) c_int {
        return switch (p) {
            inline else => |s| s.id,
        };
    }
    fn close(p: Port) void {
        switch (p) {
            inline else => |s| s.life.close(),
        }
    }
    fn release(p: Port) void {
        switch (p) {
            inline else => |s| s.release(),
        }
    }
};

gpa: std.mem.Allocator,
pw: *c.pwn_node,
ports: std.ArrayList(Port) = .empty,
processor: std.atomic.Value(?*const Processor) = .init(null),
on_links: @FieldType(Options, "on_links") = null,

/// Creates the node in PipeWire (no ports, unlinked) and starts its thread.
pub fn start(gpa: std.mem.Allocator, opts: Options) !*Node {
    const n = try gpa.create(Node);
    errdefer gpa.destroy(n);
    n.* = .{ .gpa = gpa, .pw = undefined, .on_links = opts.on_links };
    n.pw = c.pwn_start(&.{
        .name = opts.name.ptr,
        .description = if (opts.description) |d| d.ptr else null,
        .debug_env = if (opts.debug_env) |d| d.ptr else null,
        .media_class = if (opts.media_class) |m| m.ptr else null,
        .volume = opts.volume,
        .media_type = if (opts.media_type) |m| m.ptr else null,
        .driver_hz = opts.driver_hz,
        .track_links = opts.track_links,
        .user = n,
        .callbacks = .{
            .audio_in = audio.Stream.onIn,
            .audio_out = audio.Stream.onOut,
            .midi_in = midi.Stream.onIn,
            .midi_out = midi.Stream.onOut,
            .video_in = video.Stream.onIn,
            .links_changed = onLinks,
            .cycle = onCycle,
        },
    }) orelse return error.PipeWire;
    return n;
}

/// Runs on PipeWire's realtime thread once per cycle, after every input
/// port has written its stream and before any output port reads its own:
/// what it writes to an output stream leaves in this same cycle.
///   inputs:  keep a Ring.Cursor per input stream (`stream.ring.cursor()`)
///            and `take` this cycle's samples
///   outputs: `stream.write(...)` this cycle's samples
/// No blocking, no allocating. Must not touch a port's stream after
/// `remove` of that port.
pub const Processor = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, n: u32, rate: u32, nsec: u64) void,
};

/// Sets (or, null, clears) the processor. Once clearing returns, no cycle
/// runs the old one any more: it may be freed. `p` must stay put while set.
pub fn setProcessor(n: *Node, p: ?*const Processor) void {
    n.processor.store(p, .release);
    if (p == null and c.pwn_sync(n.pw) != 0) log.err("clearing the processor: a cycle is stuck", .{});
}

fn onLinks(user: ?*anyopaque) callconv(.c) void {
    const n: *Node = @ptrCast(@alignCast(user));
    if (n.on_links) |l| l.f(l.ctx);
}

/// The name (node.name) of a node linked into our input port `port`, into
/// `buf`; null when nothing is linked there, it isn't known yet, or
/// track_links is off. Any thread.
pub fn peer(n: *Node, port: [:0]const u8, buf: []u8) ?[]const u8 {
    if (c.pwn_peer(n.pw, port.ptr, buf.ptr, buf.len) != 0) return null;
    return std.mem.sliceTo(buf, 0);
}

fn onCycle(user: ?*anyopaque, frames: u32, rate: u32, nsec: u64) callconv(.c) void {
    const n: *Node = @ptrCast(@alignCast(user));
    const p = n.processor.load(.acquire) orelse return;
    p.run(p.ctx, frames, rate, nsec);
}

/// An audio input port "<node>:<name>": PipeWire writes, readers read.
pub fn audioIn(n: *Node, name: [:0]const u8, opts: audio.Options) !*audio.Stream {
    return n.add(audio.Stream, .in, name, opts);
}

/// An audio output port: a Writer writes, PipeWire plays.
pub fn audioOut(n: *Node, name: [:0]const u8, opts: audio.Options) !*audio.Stream {
    return n.add(audio.Stream, .out, name, opts);
}

/// A MIDI 2.0 input port: PipeWire writes each message, readers read.
pub fn midiIn(n: *Node, name: [:0]const u8, opts: midi.Options) !*midi.Stream {
    return n.add(midi.Stream, .in, name, opts);
}

/// A MIDI 2.0 output port: the app sends, PipeWire passes them on each cycle.
pub fn midiOut(n: *Node, name: [:0]const u8, opts: midi.Options) !*midi.Stream {
    return n.add(midi.Stream, .out, name, opts);
}

/// A raw-video input port: PipeWire's thread copies each frame in, a
/// video.Reader reads (in order, or only the newest). Formats: video.Format.
pub fn videoIn(n: *Node, name: [:0]const u8, opts: video.Stream.Options) !*video.Stream {
    return n.add(video.Stream, .in, name, opts);
}

fn add(n: *Node, comptime S: type, dir: S.Direction, name: [:0]const u8, opts: S.Options) !*S {
    try n.ports.ensureUnusedCapacity(n.gpa, 1);
    const s = try S.create(n.gpa, dir, opts);
    const kind = if (S == audio.Stream) c.PWN_AUDIO else if (S == video.Stream) c.PWN_VIDEO else c.PWN_MIDI;
    const midi1: c_int = if (S == midi.Stream) @intFromBool(opts.midi1) else 0;
    const id = c.pwn_add_port(n.pw, kind, if (dir == .in) c.PWN_IN else c.PWN_OUT, name.ptr, midi1, s);
    if (id < 0) {
        s.release(); // never published: nobody else can hold it
        log.err("adding port {s}: errno {d}", .{ name, -id });
        return error.PipeWire;
    }
    s.id = id;
    n.ports.appendAssumeCapacity(if (S == audio.Stream) .{ .audio = s } else if (S == video.Stream) .{ .video = s } else .{ .midi = s });
    return s;
}

/// Removes the port and its links. The stream stays valid for readers and
/// writers still holding it (they get error.Closed); the pointer from
/// audioIn/midiOut/... is not valid after this unless the caller holds one.
pub fn remove(n: *Node, stream: anytype) void {
    const i = for (n.ports.items, 0..) |p, i| {
        switch (p) {
            inline else => |s| if (@TypeOf(s) == @TypeOf(stream) and s == stream) break i,
        }
    } else return;
    const p = n.ports.swapRemove(i);
    p.close();
    const rc = c.pwn_remove_port(n.pw, p.id());
    if (rc != 0) {
        log.err("removing port {d}: errno {d}; its stream is leaked on purpose", .{ p.id(), -rc });
        return;
    }
    p.release();
}

/// Removes every port, destroys the node, frees what nobody else holds.
pub fn stop(n: *Node) void {
    for (n.ports.items) |p| p.close();
    const rc = c.pwn_stop(n.pw);
    if (rc != 0) {
        log.err("stopping: errno {d}; the node and its streams are leaked on purpose", .{-rc});
    } else {
        for (n.ports.items) |p| p.release();
    }
    n.ports.deinit(n.gpa);
    n.gpa.destroy(n);
}

/// The graph's rate in Hz as of the last cycle; 0 before the first.
pub fn graphRate(n: *const Node) u32 {
    return c.pwn_graph_rate(n.pw);
}
