//! Stream(Item): a ring of `slots` items with one writer and any number of
//! readers, each with its own cursor.
//!
//! - The writer never blocks or allocates: a new item takes the oldest slot
//!   that no reader holds.
//! - A reader that falls behind skips ahead and learns how many it lost.
//! - A reader holds (pins) the slot it was given until its next call or
//!   `release`, so a slow reader (pose inference, an encoder) never sees
//!   its frame overwritten mid-use.
//!
//! Slots are allocated once, at init. An Item declares how:
//!   pub const Config: type                      what a slot needs (e.g. bytes for a frame)
//!   pub fn initSlot(gpa, Config) !Item
//!   pub fn deinitSlot(*Item, gpa) void
//!   pub fn copy(dst: *Item, src: *const Item) void   no allocation

const std = @import("std");
const Time = @import("root.zig").Time;

pub fn Stream(comptime Item: type) type {
    return struct {
        const Self = @This();

        pub const Options = struct {
            slots: u32,
            item: Item.Config = .{},
        };

        slots: []Item,
        // TODO: per-slot sequence numbers and pin counts, writer's next seq.

        pub fn init(gpa: std.mem.Allocator, opts: Options) !Self {
            _ = gpa;
            _ = opts;
            @panic("TODO");
        }

        pub fn deinit(s: *Self, gpa: std.mem.Allocator) void {
            _ = s;
            _ = gpa;
            @panic("TODO");
        }

        // --- writer (one thread) -----------------------------------------

        /// Copies `item` into the next free slot and publishes it.
        pub fn push(s: *Self, item: *const Item) void {
            _ = s;
            _ = item;
            @panic("TODO");
        }

        /// Writes in place, without a copy: fill the slot `begin` gives,
        /// then `commit` it. Null when every slot is pinned (counted as lost).
        pub fn begin(s: *Self) ?*Item {
            _ = s;
            @panic("TODO");
        }
        pub fn commit(s: *Self) void {
            _ = s;
            @panic("TODO");
        }

        // --- readers (any number, one thread each) -----------------------

        /// A cursor starting at "now": it sees items pushed from here on.
        pub fn reader(s: *Self) Reader {
            return .{ .stream = s };
        }

        pub const Reader = struct {
            stream: *Self,
            cursor: u64 = 0,
            held: ?u32 = null, // the pinned slot
            /// Items skipped since this reader started (it fell behind).
            lost: u64 = 0,

            /// The next item in order; waits up to `timeout_ns`. Null on timeout.
            /// Valid until the next call or `release`.
            pub fn next(r: *Reader, timeout_ns: u64) ?*const Item {
                _ = r;
                _ = timeout_ns;
                @panic("TODO");
            }

            /// The newest item, skipping any in between (not counted as lost).
            pub fn latest(r: *Reader, timeout_ns: u64) ?*const Item {
                _ = r;
                _ = timeout_ns;
                @panic("TODO");
            }

            /// `next` without waiting: for PipeWire's realtime thread.
            pub fn poll(r: *Reader) ?*const Item {
                _ = r;
                @panic("TODO");
            }

            /// Unpins the held slot early.
            pub fn release(r: *Reader) void {
                _ = r;
                @panic("TODO");
            }
        };
    };
}
