//! Reversible operations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Event = @import("event.zig").Event;
const Kind = @import("event.zig").Kind;
const State = @import("fold.zig").State;
const Log = @import("log.zig").Log;

pub const Op = struct {
    id: []u8,
    name: []u8,
    fwd: PatchMap,
    inv: PatchMap,
    from: u64,
    to: u64,

    pub fn deinit(self: *Op, allocator: Allocator) void {
        patchMapDeinit(&self.fwd, allocator);
        patchMapDeinit(&self.inv, allocator);
        allocator.free(self.id);
        allocator.free(self.name);
    }
};

pub const PatchMap = std.StringHashMap(StringMap);
pub const StringMap = std.StringHashMap(?i64);

fn patchMapDeinit(pm: *PatchMap, allocator: Allocator) void {
    var it = pm.iterator();
    while (it.next()) |entry| {
        var inner = entry.value_ptr.iterator();
        while (inner.next()) |kv| {
            allocator.free(kv.key_ptr.*);
        }
        entry.value_ptr.deinit();
        allocator.free(entry.key_ptr.*);
    }
    pm.deinit();
}

fn clonePatchMap(pm: *const PatchMap, allocator: Allocator) !PatchMap {
    var copy = PatchMap.init(allocator);
    errdefer copy.deinit();
    var it = pm.iterator();
    while (it.next()) |entry| {
        var inner = StringMap.init(allocator);
        errdefer inner.deinit();
        var inner_it = entry.value_ptr.iterator();
        while (inner_it.next()) |kv| {
            const key = try allocator.dupe(u8, kv.key_ptr.*);
            try inner.put(key, kv.value_ptr.*);
        }
        const path = try allocator.dupe(u8, entry.key_ptr.*);
        try copy.put(path, inner);
    }
    return copy;
}

pub fn invert(op: *const Op, allocator: Allocator) !Op {
    const id_buf = try allocator.alloc(u8, 0);
    return Op{
        .id = id_buf,
        .name = try std.fmt.allocPrint(allocator, "undo:{s}", .{op.name}),
        .fwd = try clonePatchMap(&op.inv, allocator),
        .inv = try clonePatchMap(&op.fwd, allocator),
        .from = op.from,
        .to = op.to,
    };
}

pub fn applyOp(state: *const State, op: *const Op) !State {
    var next_state = try state.clone();
    errdefer next_state.deinit();

    var it = op.fwd.iterator();
    while (it.next()) |entry| {
        const path = entry.key_ptr.*;
        const fields = entry.value_ptr;

        const entry2 = try next_state.nodes.getOrPut(path);
        if (!entry2.found_existing) {
            entry2.value_ptr.* = std.StringHashMap(i64).init(next_state.allocator);
            entry2.key_ptr.* = try next_state.allocator.dupe(u8, path);
        }
        const node = entry2.value_ptr;

        var fit = fields.iterator();
        while (fit.next()) |f| {
            if (f.value_ptr.*) |v| {
                const ie = try node.getOrPut(f.key_ptr.*);
                if (!ie.found_existing) {
                    ie.key_ptr.* = try next_state.allocator.dupe(u8, f.key_ptr.*);
                }
                ie.value_ptr.* = v;
            } else {
                _ = node.remove(f.key_ptr.*);
            }
        }

        if (node.count() == 0) {
            node.deinit();
            _ = next_state.nodes.remove(path);
        }
    }
    return next_state;
}

fn applyEventToState(state: *State, event: *const Event) !void {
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
                entry.key_ptr.* = try state.allocator.dupe(u8, event.payload.path);
            }
            const node = entry.value_ptr;

            var fit = event.payload.fields.iterator();
            while (fit.next()) |f| {
                if (f.value_ptr.*) |val| {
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

pub fn coalesce(events: []const Event, allocator: Allocator) ![]Op {
    if (events.len == 0) return &[_]Op{};

    var ops = std.ArrayList(Op).empty;
    errdefer {
        for (ops.items) |*op| op.deinit(allocator);
        ops.deinit(allocator);
    }

    var groups = std.ArrayList(std.ArrayList(*const Event)).empty;
    defer {
        for (groups.items) |*g| g.deinit(allocator);
        groups.deinit(allocator);
    }

    var current = std.ArrayList(*const Event).empty;
    var in_gesture = false;

    for (0..events.len) |i| {
        const event = &events[i];
        if (current.items.len == 0) {
            in_gesture = event.kind == .mark_open;
            try current.append(allocator, event);
        } else {
            const prev = current.items[current.items.len - 1];
            const same_writer = event.w == prev.w;
            const same_path = std.mem.eql(u8, event.payload.path, prev.payload.path);
            const close_gesture = in_gesture and event.kind == .mark_close;
            const open_gesture = event.kind == .mark_open;
            const gap_large = @as(i64, @intCast(event.t)) - @as(i64, @intCast(prev.t)) >= 12;
            const should_close = !in_gesture and (open_gesture or !same_writer or !same_path or gap_large);

            if (close_gesture) {
                try current.append(allocator, event);
                try groups.append(allocator, current);
                current = std.ArrayList(*const Event).empty;
                in_gesture = false;
            } else if (should_close) {
                try groups.append(allocator, current);
                current = std.ArrayList(*const Event).empty;
                try current.append(allocator, event);
                in_gesture = event.kind == .mark_open;
            } else {
                try current.append(allocator, event);
            }
        }
    }

    if (current.items.len > 0) {
        try groups.append(allocator, current);
    }

    var fold_state = State.init(allocator);
    defer fold_state.deinit();

    var group_start_idx: usize = 0;
    for (0..groups.items.len) |gi| {
        const group = &groups.items[gi];
        const first = group.items[0];

        const name = switch (first.kind) {
            .mark_open, .mark_close => try std.fmt.allocPrint(allocator, "gesture:{s}", .{first.payload.path}),
            .set => try std.fmt.allocPrint(allocator, "set:{s}", .{first.payload.path}),
            .remove => try std.fmt.allocPrint(allocator, "remove:{s}", .{first.payload.path}),
        };

        var modified = std.StringHashMap(std.StringHashMap(void)).init(allocator);
        defer {
            var it2 = modified.iterator();
            while (it2.next()) |m| {
                m.value_ptr.deinit();
            }
            modified.deinit();
        }

        for (0..group.items.len) |ei| {
            const e = group.items[ei];
            if (e.kind == .set) {
                var entry = try modified.getOrPut(e.payload.path);
                if (!entry.found_existing) {
                    entry.value_ptr.* = std.StringHashMap(void).init(allocator);
                }
                var it2 = e.payload.fields.iterator();
                while (it2.next()) |f| {
                    _ = try entry.value_ptr.getOrPut(f.key_ptr.*);
                }
            } else if (e.kind == .remove) {
                var entry = try modified.getOrPut(e.payload.path);
                if (!entry.found_existing) {
                    entry.value_ptr.* = std.StringHashMap(void).init(allocator);
                }
                if (e.payload.fields.count() == 0) {
                    if (fold_state.nodes.get(e.payload.path)) |node| {
                        var it2 = node.iterator();
                        while (it2.next()) |kv| {
                            _ = try entry.value_ptr.getOrPut(kv.key_ptr.*);
                        }
                    }
                } else {
                    var it2 = e.payload.fields.iterator();
                    while (it2.next()) |f| {
                        _ = try entry.value_ptr.getOrPut(f.key_ptr.*);
                    }
                }
            }
        }

        var inv = PatchMap.init(allocator);
        errdefer inv.deinit();
        var min_it = modified.iterator();
        while (min_it.next()) |entry| {
            var path_inv = StringMap.init(allocator);
            var fields_it = entry.value_ptr.iterator();
            while (fields_it.next()) |f| {
                const old_val = fold_state.field(entry.key_ptr.*, f.key_ptr.*);
                const key = try allocator.dupe(u8, f.key_ptr.*);
                try path_inv.put(key, old_val);
            }
            const path = try allocator.dupe(u8, entry.key_ptr.*);
            try inv.put(path, path_inv);
        }

        for (0..group.items.len) |ei| {
            try applyEventToState(&fold_state, group.items[ei]);
        }

        var fwd = PatchMap.init(allocator);
        errdefer fwd.deinit();
        var mf_it = modified.iterator();
        while (mf_it.next()) |entry| {
            var path_fwd = StringMap.init(allocator);
            var fields_it = entry.value_ptr.iterator();
            while (fields_it.next()) |f| {
                const new_val = fold_state.field(entry.key_ptr.*, f.key_ptr.*);
                const key = try allocator.dupe(u8, f.key_ptr.*);
                try path_fwd.put(key, new_val);
            }
            const path = try allocator.dupe(u8, entry.key_ptr.*);
            try fwd.put(path, path_fwd);
        }

        const op = Op{
            .id = try allocator.alloc(u8, 0),
            .name = name,
            .fwd = fwd,
            .inv = inv,
            .from = @as(u64, @intCast(group_start_idx)),
            .to = @as(u64, @intCast(group_start_idx + group.items.len - 1)),
        };

        try ops.append(allocator, op);
        group_start_idx += group.items.len;
    }

    return ops.toOwnedSlice(allocator);
}

const testing = std.testing;
const Payload = @import("event.zig").Payload;

test "drag coalesces to one op" {
    const allocator = testing.allocator;

    var log = Log.init(allocator);
    defer log.deinit();

    var p0 = try Payload.init(allocator, "box/1");
    defer p0.deinit();
    _ = try log.append(1000, .human, .mark_open, &p0);

    for (0..30) |i| {
        var p = try Payload.init(allocator, "box/1");
        try p.with("x", @as(i64, @intCast(i + 1)));
        try p.with("y", @as(i64, @intCast((i + 1) * 2)));
        _ = try log.append(1001 + @as(u64, @intCast(i)), .human, .set, &p);
        p.deinit();
    }

    var p31 = try Payload.init(allocator, "box/1");
    defer p31.deinit();
    _ = try log.append(1031, .human, .mark_close, &p31);

    const ops = try coalesce(log.items(), allocator);
    defer {
        for (ops) |*op| op.deinit(allocator);
        allocator.free(ops);
    }

    try testing.expectEqual(@as(usize, 1), ops.len);
    try testing.expectEqualStrings("gesture:box/1", ops[0].name);
}

test "gap 200ms non-merge" {
    const allocator = testing.allocator;

    var log = Log.init(allocator);
    defer log.deinit();

    var p1 = try Payload.init(allocator, "box/1");
    defer p1.deinit();
    try p1.with("x", 10);
    _ = try log.append(1000, .human, .set, &p1);

    var p2 = try Payload.init(allocator, "box/1");
    defer p2.deinit();
    try p2.with("x", 20);
    _ = try log.append(1200, .human, .set, &p2);

    const ops = try coalesce(log.items(), allocator);
    defer {
        for (ops) |*op| op.deinit(allocator);
        allocator.free(ops);
    }

    try testing.expectEqual(@as(usize, 2), ops.len);
}
