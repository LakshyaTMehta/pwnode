//! A port's stream can outlive its port: readers on other threads may still
//! hold it when the port is removed. So a stream counts its holders and is
//! freed by the last one.
//!
//!   - the node holds one reference from the port's creation until its removal
//!   - each reader holds one from creation until its `deinit`
//!   - PipeWire's realtime thread holds none: removal waits it out instead
//!     (src/pw/node.h)
//!
//! Removing a port also closes its stream, so a reader blocked on it wakes
//! (error.Closed) and lets go.

const std = @import("std");

pub const Life = struct {
    refs: std.atomic.Value(u32) = .init(1), // the node's
    closed: std.atomic.Value(bool) = .init(false),

    pub fn retain(l: *Life) void {
        const old = l.refs.fetchAdd(1, .monotonic);
        std.debug.assert(old > 0); // retaining a freed stream
    }

    /// True when that was the last reference: the caller frees.
    pub fn release(l: *Life) bool {
        const old = l.refs.fetchSub(1, .acq_rel);
        std.debug.assert(old > 0);
        return old == 1;
    }

    pub fn close(l: *Life) void {
        l.closed.store(true, .release);
    }

    pub fn isClosed(l: *const Life) bool {
        return l.closed.load(.acquire);
    }
};

test "the last release frees" {
    var l: Life = .{};
    l.retain(); // a reader
    try std.testing.expect(!l.release()); // the node lets go
    try std.testing.expect(l.release()); // the reader was last
}
