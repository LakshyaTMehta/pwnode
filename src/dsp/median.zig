//! Median of the last few lag readings: one bad reading changes nothing, and
//! a real jump (a reset network buffer) wins after three readings agree.

const std = @import("std");

const size = 5;

pub const Median = struct {
    items: [size]i32 = @splat(0),
    len: usize = 0,
    next: usize = 0,

    pub fn push(self: *Median, v: i32) void {
        self.items[self.next] = v;
        self.next = (self.next + 1) % size;
        self.len = @min(self.len + 1, size);
    }

    pub fn value(self: Median) ?i32 {
        if (self.len == 0) return null;
        var s = self.items;
        const v = s[0..self.len];
        std.mem.sort(i32, v, {}, std.sort.asc(i32));
        return v[self.len / 2];
    }
};

test "ignores an outlier, follows a jump" {
    var m: Median = .{};
    try std.testing.expectEqual(@as(?i32, null), m.value());
    for ([_]i32{ 100, 101, 5000, 100 }) |v| m.push(v);
    try std.testing.expectEqual(@as(?i32, 101), m.value());
    for ([_]i32{ 300, 301, 300 }) |v| m.push(v);
    try std.testing.expectEqual(@as(?i32, 300), m.value());
}
