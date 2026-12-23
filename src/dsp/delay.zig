//! One input's alignment delay, in whole samples. A new delay fades in over
//! `fade_len` samples (crossfading the old and new read points), so changes
//! never click.

const std = @import("std");

pub const length = 1 << 16; // max delay: 1.36 s at 48 kHz
const mask = length - 1;

pub const Delay = struct {
    buf: [length]f32,
    w: usize,
    cur: usize,
    next: usize,
    want: usize,
    fade: usize, // samples left in the current crossfade
    fade_len: usize,

    pub fn init(self: *Delay, fade_len: usize) void {
        @memset(&self.buf, 0);
        self.w = 0;
        self.cur = 0;
        self.next = 0;
        self.want = 0;
        self.fade = 0;
        self.fade_len = @max(fade_len, 1);
    }

    pub fn set(self: *Delay, d: usize) void {
        self.want = @min(d, length - 1);
    }

    pub fn process(self: *Delay, in: []const f32, out: []f32) void {
        for (in, out) |x, *y| {
            self.buf[self.w] = x;
            if (self.fade == 0 and self.want != self.cur) {
                self.next = self.want;
                self.fade = self.fade_len;
            }
            const a = self.buf[(self.w + length - self.cur) & mask];
            if (self.fade > 0) {
                const b = self.buf[(self.w + length - self.next) & mask];
                const t = 1.0 - @as(f32, @floatFromInt(self.fade)) / @as(f32, @floatFromInt(self.fade_len));
                y.* = a + (b - a) * t;
                self.fade -= 1;
                if (self.fade == 0) self.cur = self.next;
            } else {
                y.* = a;
            }
            self.w = (self.w + 1) & mask;
        }
    }
};

test "delays, and moves to a new delay without jumping" {
    const d = try std.testing.allocator.create(Delay);
    defer std.testing.allocator.destroy(d);
    d.init(8);
    d.set(3);

    var in: [64]f32 = undefined;
    for (&in, 0..) |*v, i| v.* = @floatFromInt(i);
    var out: [64]f32 = undefined;
    d.process(&in, &out);
    // after the 8-sample fade, out[i] = i - 3
    for (8..64) |i| try std.testing.expectEqual(@as(f32, @floatFromInt(i - 3)), out[i]);
    // never steps by more than the ramp allows during the fade
    for (1..8) |i| try std.testing.expect(@abs(out[i] - out[i - 1]) <= 1.5);
}
