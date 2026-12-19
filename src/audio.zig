//! Audio ports: mono float samples at the graph's rate (DSP ports: PipeWire
//! mixes and converts whatever is linked). One port is one channel.
//!
//!   const mic = try node.audioIn("mic", .{});       // *audio.Stream
//!   var r: audio.Reader = .init(mic, .{ .rate = 16_000, .chunk = 1600 });
//!
//!   const out = try node.audioOut("speaker", .{});
//!   var w: audio.Writer = .init(out, 16_000);

pub const Stream = @import("audio/Stream.zig");
pub const Reader = @import("audio/Reader.zig");
pub const Writer = @import("audio/Writer.zig");
pub const Ring = @import("audio/Ring.zig");
pub const Resampler = @import("audio/Resampler.zig");

pub const Options = Stream.Options;
