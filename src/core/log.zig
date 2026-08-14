//! The append-only log. `append` is the only write.
//! Faithful port of valoric-typescript/core/src/log.rs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Event = @import("event.zig").Event;
const Writer = @import("event.zig").Writer;
const Kind = @import("event.zig").Kind;
const Payload = @import("event.zig").Payload;

pub const Log = struct {
    events: std.ArrayList(Event),
    allocator: Allocator,

    pub fn init(allocator: Allocator) Log {
        return .{ .events = std.ArrayList(Event).empty, .allocator = allocator };
    }

    pub fn deinit(self: *Log) void {
        for (self.events.items) |*event| event.deinit();
        self.events.deinit(self.allocator);
    }

    /// Record an event. Clones the payload. Returns its `seq`.
    pub fn append(self: *Log, t: u64, w: Writer, kind: Kind, payload: *const Payload) !u64 {
        const seq = self.events.items.len;
        const payload_clone = try payload.clone(self.allocator);
        try self.events.append(self.allocator, .{ .seq = seq, .t = t, .w = w, .kind = kind, .payload = payload_clone });
        return seq;
    }

    pub fn items(self: *const Log) []const Event { return self.events.items; }
    pub fn len(self: *const Log) usize { return self.events.items.len; }
    pub fn isEmpty(self: *const Log) bool { return self.events.items.len == 0; }
};

const testing = std.testing;

test "seq is dense and monotonic" {
    var log = Log.init(testing.allocator);
    defer log.deinit();

    const writers = [_]Writer{ .human, .golem, .import };
    for (0..1000) |i| {
        const w = writers[i % 3];
        var p = try Payload.init(testing.allocator, "a");
        defer p.deinit();
        _ = try log.append(9999 - @as(u64, @intCast(i)), w, .set, &p);
    }

    try testing.expectEqual(@as(usize, 1000), log.len());
    const events = log.items();
    for (0..events.len) |i| {
        try testing.expectEqual(@as(u64, @intCast(i)), events[i].seq);
    }
}

test "append returns the assigned seq" {
    var log = Log.init(testing.allocator);
    defer log.deinit();

    var p1 = try Payload.init(testing.allocator, "a");
    defer p1.deinit();
    try testing.expectEqual(@as(u64, 0), try log.append(1, .human, .mark_open, &p1));

    var p2 = try Payload.init(testing.allocator, "a");
    defer p2.deinit();
    try testing.expectEqual(@as(u64, 1), try log.append(2, .human, .mark_close, &p2));
}
