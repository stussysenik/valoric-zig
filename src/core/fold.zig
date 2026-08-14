//! The pure fold. Reads `seq`, `w`, `kind`, and payload — never `t`.
//! Faithful port of valoric-typescript/core/src/fold.rs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Event = @import("event.zig").Event;
const Kind = @import("event.zig").Kind;
const Log = @import("log.zig").Log;

pub const State = struct {
    nodes: std.StringHashMap(std.StringHashMap(i64)),
    allocator: Allocator,

    pub fn init(allocator: Allocator) State {
        return .{ .nodes = std.StringHashMap(std.StringHashMap(i64)).init(allocator), .allocator = allocator };
    }

    pub fn deinit(self: *State) void {
        // Both outer (path) and inner (field) keys are owned dupes — see
        // applyEvent/clone, which dupe on insert. Free both levels.
        var it = self.nodes.iterator();
        while (it.next()) |entry| {
            var inner = entry.value_ptr.iterator();
            while (inner.next()) |kv| {
                self.allocator.free(kv.key_ptr.*);
            }
            entry.value_ptr.deinit();
            self.allocator.free(entry.key_ptr.*);
        }
        self.nodes.deinit();
    }

    pub fn clone(self: *const State) !State {
        var copy = State.init(self.allocator);
        errdefer copy.deinit();
        var it = self.nodes.iterator();
        while (it.next()) |entry| {
            var inner = std.StringHashMap(i64).init(self.allocator);
            var inner_it = entry.value_ptr.iterator();
            while (inner_it.next()) |kv| {
                const key = try self.allocator.dupe(u8, kv.key_ptr.*);
                try inner.put(key, kv.value_ptr.*);
            }
            const path = try self.allocator.dupe(u8, entry.key_ptr.*);
            try copy.nodes.put(path, inner);
        }
        return copy;
    }

    pub fn get(self: *const State, path: []const u8) ?std.StringHashMap(i64) {
        return self.nodes.get(path);
    }

    pub fn field(self: *const State, path: []const u8, key: []const u8) ?i64 {
        const node_map = self.nodes.get(path) orelse return null;
        return node_map.get(key);
    }

    pub fn len(self: *const State) usize { return self.nodes.count(); }
    pub fn isEmpty(self: *const State) bool { return self.nodes.count() == 0; }
};

pub fn fold(events: []const Event, allocator: Allocator) !State {
    var state = State.init(allocator);
    errdefer state.deinit();
    for (events) |*event| try applyEvent(&state, event);
    return state;
}

fn applyEvent(state: *State, event: *const Event) !void {
    switch (event.kind) {
        .set => {
            var has_value = false;
            var it = event.payload.fields.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != null) { has_value = true; break; }
            }
            if (!has_value) return;

            const entry = try state.nodes.getOrPut(event.payload.path);
            if (!entry.found_existing) {
                entry.value_ptr.* = std.StringHashMap(i64).init(state.allocator);
                // Take ownership of the outer key: the map stored an alias to
                // the log's path, so dup it (matches what clone() does).
                entry.key_ptr.* = try state.allocator.dupe(u8, event.payload.path);
            }
            const node = entry.value_ptr;

            var fit = event.payload.fields.iterator();
            while (fit.next()) |f| {
                if (f.value_ptr.*) |val| {
                    // Only dupe the inner key when it's new; put() keeps the
                    // existing key on update, so a blind dupe would leak.
                    const ie = try node.getOrPut(f.key_ptr.*);
                    if (!ie.found_existing) {
                        ie.key_ptr.* = try state.allocator.dupe(u8, f.key_ptr.*);
                    }
                    ie.value_ptr.* = val;
                }
            }
        },
        .remove => {
            const entry = state.nodes.getEntry(event.payload.path);
            if (entry == null) return;
            const node = entry.?.value_ptr;

            if (event.payload.fields.count() == 0) {
                node.deinit();
                _ = state.nodes.remove(event.payload.path);
                return;
            }

            var fit = event.payload.fields.iterator();
            while (fit.next()) |f| {
                _ = node.remove(f.key_ptr.*);
            }

            if (node.count() == 0) {
                node.deinit();
                _ = state.nodes.remove(event.payload.path);
            }
        },
        .mark_open, .mark_close => {},
    }
}

const testing = std.testing;

test "marks carry no state" {
    var log = Log.init(testing.allocator);
    defer log.deinit();

    var pm1 = try Payload.init(testing.allocator, "box/1");
    defer pm1.deinit();
    _ = try log.append(1, .human, .mark_open, &pm1);

    var ps = try Payload.init(testing.allocator, "box/1");
    defer ps.deinit();
    try ps.with("x", 148);
    _ = try log.append(2, .human, .set, &ps);

    var pm2 = try Payload.init(testing.allocator, "box/1");
    defer pm2.deinit();
    _ = try log.append(3, .human, .mark_close, &pm2);

    var state = try fold(log.items(), testing.allocator);
    defer state.deinit();

    try testing.expectEqual(@as(?i64, 148), state.field("box/1", "x"));
}

test "later write wins, untouched survives" {
    var log = Log.init(testing.allocator);
    defer log.deinit();

    var p1 = try Payload.init(testing.allocator, "a");
    defer p1.deinit();
    try p1.with("x", 1);
    try p1.with("y", 2);
    _ = try log.append(1, .human, .set, &p1);

    var p2 = try Payload.init(testing.allocator, "a");
    defer p2.deinit();
    try p2.with("x", 9);
    _ = try log.append(2, .golem, .set, &p2);

    var state = try fold(log.items(), testing.allocator);
    defer state.deinit();

    try testing.expectEqual(@as(?i64, 9), state.field("a", "x"));
    try testing.expectEqual(@as(?i64, 2), state.field("a", "y"));
}

const Payload = @import("event.zig").Payload;
