//! Valoric CLI — demonstrates the full valoric idea:
//! append-only event log, pure fold, reversible ops, undo/redo.

const std = @import("std");
const core = @import("core");
const Event = core.Event;
const Writer = core.Writer;
const Kind = core.Kind;
const Payload = core.Payload;
const Log = core.Log;
const State = core.State;
const Op = core.Op;
const foldEvents = core.foldEvents;
const coalesce = core.coalesce;
const applyOp = core.applyOp;
const invert = core.invert;
const serializeLog = core.serializeLog;
const parseLog = core.parseLog;

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    std.debug.print("\n=== Valoric Document Core (Zig) ===\n\n", .{});

    // 1. Create a log and append events
    var log = Log.init(allocator);
    defer log.deinit();

    std.debug.print("1. Appending events...\n", .{});

    var p1 = try Payload.init(allocator, "box/1");
    defer p1.deinit();
    try p1.with("x", 10);
    _ = try log.append(1000, .human, .set, &p1);
    std.debug.print("   Event 0: set box/1.x = 10\n", .{});

    var p2 = try Payload.init(allocator, "box/1");
    defer p2.deinit();
    try p2.with("y", 20);
    _ = try log.append(1001, .human, .set, &p2);
    std.debug.print("   Event 1: set box/1.y = 20\n", .{});

    var p3 = try Payload.init(allocator, "box/2");
    defer p3.deinit();
    try p3.with("x", 100);
    _ = try log.append(1002, .human, .set, &p3);
    std.debug.print("   Event 2: set box/2.x = 100\n", .{});

    var p4 = try Payload.init(allocator, "box/1");
    defer p4.deinit();
    try p4.with("x", 15);
    _ = try log.append(1003, .human, .set, &p4);
    std.debug.print("   Event 3: set box/1.x = 15\n", .{});

    std.debug.print("   Total events: {d}\n\n", .{log.len()});

    // 2. Fold events into state
    std.debug.print("2. Folding events into state...\n", .{});
    var state = try foldEvents(log.items(), allocator);
    defer state.deinit();

    if (state.get("box/1")) |_| {
        std.debug.print("   box/1.x = {d}\n", .{state.field("box/1", "x").?});
        std.debug.print("   box/1.y = {d}\n", .{state.field("box/1", "y").?});
    }
    if (state.get("box/2")) |_| {
        std.debug.print("   box/2.x = {d}\n", .{state.field("box/2", "x").?});
    }
    std.debug.print("\n", .{});

    // 3. Coalesce events into ops
    std.debug.print("3. Coalescing events into ops...\n", .{});
    const ops = try coalesce(log.items(), allocator);
    defer {
        for (ops) |*op| op.deinit(allocator);
        allocator.free(ops);
    }

    for (ops, 0..) |op, i| {
        std.debug.print("   Op {d}: {s} (events {d}-{d})\n", .{ i, op.name, op.from, op.to });
    }
    std.debug.print("\n", .{});

    // 4. Apply ops to empty state
    std.debug.print("4. Applying ops to empty state...\n", .{});
    var built_state = State.init(allocator);
    defer built_state.deinit();

    for (ops) |*op| {
        const new_state = try applyOp(&built_state, op);
        built_state.deinit();
        built_state = new_state;
    }

    std.debug.print("   box/1.x = {d}\n", .{built_state.field("box/1", "x").?});
    std.debug.print("   box/1.y = {d}\n", .{built_state.field("box/1", "y").?});
    std.debug.print("   box/2.x = {d}\n\n", .{built_state.field("box/2", "x").?});

    // 5. Undo last op
    std.debug.print("5. Undoing last op...\n", .{});
    if (ops.len > 0) {
        const last_op = &ops[ops.len - 1];
        var inverted = try invert(last_op, allocator);
        defer inverted.deinit(allocator);

        const undone_state = try applyOp(&built_state, &inverted);
        built_state.deinit();
        built_state = undone_state;

        std.debug.print("   After undo:\n", .{});
        std.debug.print("   box/1.x = {d}\n", .{built_state.field("box/1", "x").?});
        std.debug.print("   box/1.y = {d}\n", .{built_state.field("box/1", "y").?});
        std.debug.print("   box/2.x = {d}\n\n", .{built_state.field("box/2", "x").?});
    }

    // 6. Serialize log to NDJSON
    std.debug.print("6. Serializing log to NDJSON...\n", .{});
    const ndjson = try serializeLog(log.items(), allocator);
    defer allocator.free(ndjson);

    std.debug.print("   NDJSON ({d} bytes):\n", .{ndjson.len});
    std.debug.print("   {s}\n\n", .{ndjson});

    // 7. Parse NDJSON back
    std.debug.print("7. Parsing NDJSON back...\n", .{});
    const parsed = try parseLog(ndjson, allocator);
    defer {
        for (parsed) |*e| e.deinit();
        allocator.free(parsed);
    }

    std.debug.print("   Parsed {d} events\n", .{parsed.len});
    for (parsed, 0..) |e, i| {
        std.debug.print("   Event {d}: {s} {s}\n", .{ i, e.kind.asStr(), e.payload.path });
    }
    std.debug.print("\n", .{});

    // 8. Verify round-trip
    std.debug.print("8. Verifying round-trip...\n", .{});
    var parsed_state = try foldEvents(parsed, allocator);
    defer parsed_state.deinit();

    if (state.get("box/1")) |_| {
        if (parsed_state.get("box/1")) |_| {
            try std.testing.expectEqual(state.field("box/1", "x").?, parsed_state.field("box/1", "x").?);
            std.debug.print("   box/1.x matches: {d}\n", .{state.field("box/1", "x").?});
        }
    }

    std.debug.print("\n=== Valoric Core Demo Complete ===\n\n", .{});
}
