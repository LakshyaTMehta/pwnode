//! pwnode: PipeWire nodes whose ports are streams, added and removed while
//! the node runs.
//!
//!   input port:  PipeWire's thread writes the stream, the app reads
//!   output port: the app writes, PipeWire's thread reads once per graph cycle
//!
//!   audio  done: audio.Stream (in/out), audio.Reader, audio.Writer
//!   video  inputs: video.Stream, video.Reader (frames in order or newest), video.convert
//!   midi   done: midi.Stream (in/out, UMP), midi.Reader, midi.Json (lines over SysEx), midi.Lines (+ notes/controllers as JSON)
//!   graph  the whole graph: every node, port and link (properties, state); links made and removed
//!
//! Nodes start unlinked (node.autoconnect=false, node.dont-fallback=true);
//! links are made by hand and kept by the session manager.

pub const Node = @import("Node.zig");
pub const Graph = @import("Graph.zig");
pub const audio = @import("audio.zig");
pub const video = @import("video.zig");
pub const midi = @import("midi.zig");

/// Nanoseconds on PipeWire's clock (CLOCK_MONOTONIC).
pub const Time = u64;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("life.zig");
    _ = @import("audio/Ring.zig");
    _ = @import("audio/Stream.zig");
    _ = @import("audio/Reader.zig");
    _ = @import("audio/Resampler.zig");
    _ = @import("midi/Ring.zig");
    _ = @import("midi/Stream.zig");
    _ = @import("midi/ump.zig");
    _ = @import("midi/sysex.zig");
    _ = @import("midi/message.zig");
    _ = @import("midi.zig");
    _ = @import("video/Ring.zig");
    _ = @import("video/convert.zig");
}
