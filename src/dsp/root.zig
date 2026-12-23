//! pwnode-dsp: signal processing for nodes, apart from pwnode itself (it links
//! speexdsp, which plain nodes don't need). Realtime-safe after setup unless noted.
//!
//!   Echo     an echo canceller for up to 8 mics against one reference (what a speaker
//!            played): lag tracking (EchoLag), alignment, speexdsp per mic (Speex)
//!   gcc      GCC-PHAT: how far one signal lags another (EchoLag's)
//!   fft      the FFT behind it
//!   median   a running median of a few readings
//!   delay    a delay line whose length changes with a crossfade

pub const Echo = @import("Echo.zig");
pub const EchoLag = @import("EchoLag.zig");
pub const Speex = @import("Speex.zig");
pub const gcc = @import("gcc.zig");
pub const fft = @import("fft.zig");
pub const median = @import("median.zig");
pub const delay = @import("delay.zig");

test {
    _ = Echo;
    _ = EchoLag;
    _ = Speex;
    _ = gcc;
    _ = fft;
    _ = median;
    _ = delay;
}
