//! Valoric WASM API — the kernel compiled for the web.
//!
//! Exposes the pure IR runtime to JavaScript through a single `process`
//! function. JS sends a null-terminated JSON request string in WASM memory;
//! the kernel writes the JSON response into a scratch buffer and returns a
//! pointer to it. This single-entry design sidesteps WASM export-section
//! stripping — only one symbol needs to survive the linker.
//!
//! Request  :
//!   { "op": "init" }
//!   { "op": "render" }
//!   { "op": "act", "action": { "type": "incr", "cell": "counter" } }
//!
//! Response :
//!   { "ok": true, "data": "<render JSON>" }
//!   { "ok": false, "err": "<message>" }

const std = @import("std");
const ir = @import("ir/ir.zig");
const types = ir.types;
const runtime = ir.runtime;
const demo = @import("app/demo.zig");

// ---------------------------------------------------------------------------
// Global state
// ---------------------------------------------------------------------------

var g_app: types.App = undefined;
var g_rt: runtime.Runtime = undefined;
var g_scratch: std.heap.ArenaAllocator = undefined;
var g_buf: std.ArrayList(u8) = undefined;
var g_initd = false;

fn ensureInit() !void {
    if (g_initd) return;
    g_scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const alloc = std.heap.page_allocator;
    g_app = try demo.build(alloc);
    g_rt = runtime.Runtime.init(&g_app, alloc);
    g_initd = true;
}

// WASM entry point — empty, the module is a library.
export fn _start() void {}

/// Process a JSON request. `ptr` points to a null-terminated request string
/// in WASM memory (written by JS via direct memory access). Returns a pointer
/// to a null-terminated JSON response in a scratch buffer. Valid until the
/// next `process()` call.
export fn process(ptr: [*]const u8) *u8 {
    if (ensureInit()) {} else |_| return errResp("init failed");

    // Reset scratch arena for this frame.
    g_scratch.deinit();
    g_scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const alloc = g_scratch.allocator();

    // Read request string.
    var len: usize = 0;
    while (ptr[len] != 0) : (len += 1) {}
    const req_str = ptr[0..len];

    // Parse request.
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, req_str, .{}) catch return errResp("bad json");
    defer parsed.deinit();
    const obj = parsed.value.object;

    const op = obj.get("op").?.string;

    g_buf = std.ArrayList(u8).empty;
    defer g_buf.deinit(alloc);

    if (std.mem.eql(u8, op, "init")) {
        okResp(alloc, "\"init\"");
    } else if (std.mem.eql(u8, op, "render")) {
        serializeApp(alloc) catch return errResp("serialize failed");
        const owned = g_buf.toOwnedSlice(alloc) catch return errResp("oom");
        return @ptrCast(owned.ptr);
    } else if (std.mem.eql(u8, op, "act")) {
        const action_json = obj.get("action").?;
        parseAndApply(action_json) catch return errResp("action failed");
        okResp(alloc, "\"applied\"");
    } else {
        return errResp("unknown op");
    }

    const owned = g_buf.toOwnedSlice(alloc) catch return errResp("oom");
    return @ptrCast(owned.ptr);
}

var g_err_buf: [256]u8 = undefined;

fn errResp(msg: []const u8) *u8 {
    const len = @min(msg.len, g_err_buf.len - 1);
    @memcpy(g_err_buf[0..len], msg[0..len]);
    g_err_buf[len] = 0;
    return &g_err_buf[0];
}

fn okResp(alloc: std.mem.Allocator, data: []const u8) void {
    g_buf.appendSlice(alloc, "{\"ok\":true,\"data\":") catch {};
    g_buf.appendSlice(alloc, data) catch {};
    g_buf.appendSlice(alloc, "}") catch {};
}

// ---------------------------------------------------------------------------
// Render JSON builder
// ---------------------------------------------------------------------------

fn serializeApp(alloc: std.mem.Allocator) error{OutOfMemory}!void {
    try g_buf.appendSlice(alloc, "{\"nodes\":{");
    try serializeKind(alloc, g_rt.app.root.k, g_rt.app.root.id, true);
    try g_buf.appendSlice(alloc, "}}");
}

fn serializeKind(alloc: std.mem.Allocator, k: types.NodeKind, id: []const u8, first: bool) error{OutOfMemory}!void {
    if (!first) try g_buf.append(alloc, ',');
    try g_buf.append(alloc, '"');
    try g_buf.appendSlice(alloc, id);
    try g_buf.appendSlice(alloc, "\":");

    switch (k) {
        .screen => |s| {
            try g_buf.appendSlice(alloc, "{\"t\":\"screen\",\"ch\":[");
            try serializeKids(alloc, s.kids);
            try g_buf.appendSlice(alloc, "]}");
        },
        .stack => |s| {
            try g_buf.appendSlice(alloc, "{\"t\":\"stack\",\"d\":\"");
            try g_buf.append(alloc, if (s.dir == .h) 'h' else 'v');
            try g_buf.appendSlice(alloc, "\",\"ch\":[");
            try serializeKids(alloc, s.kids);
            try g_buf.appendSlice(alloc, "]}");
        },
        .grid => |g| {
            try g_buf.appendSlice(alloc, "{\"t\":\"grid\",\"cols\":\"");
            const cols_str = switch (g.cols) {
                .c2 => "2", .c3 => "3", .c4 => "4", .c6 => "6",
            };
            try g_buf.appendSlice(alloc, cols_str);
            try g_buf.appendSlice(alloc, "\",\"ch\":[");
            try serializeKids(alloc, g.kids);
            try g_buf.appendSlice(alloc, "]}");
        },
        .each => |ea| {
            try g_buf.appendSlice(alloc, "{\"t\":\"each\",\"src\":\"");
            try g_buf.appendSlice(alloc, ea.src);
            try g_buf.appendSlice(alloc, "\",\"items\":[");
            const list = g_rt.cellValue(ea.src) catch null orelse types.Val{ .list = .{ .of = .{ .rec = &[_]types.Field{} }, .items = &[_]types.Val{} } };
            if (list == .list) {
                for (list.list.items, 0..) |item, i| {
                    if (i > 0) try g_buf.append(alloc, ',');
                    g_rt.setRow(item);
                    try g_buf.appendSlice(alloc, "{\"key\":");
                    const key_val = item.rec.get("key");
                    if (key_val) |kv| {
                        if (kv == .str) {
                            try g_buf.append(alloc, '"');
                            try escapeJson(alloc, kv.str);
                            try g_buf.append(alloc, '"');
                        } else {
                            try g_buf.appendSlice(alloc, "null");
                        }
                    } else {
                        try g_buf.appendSlice(alloc, "null");
                    }
                    try g_buf.appendSlice(alloc, ",\"ch\":[");
                    try serializeKids(alloc, ea.kids);
                    try g_buf.appendSlice(alloc, "]}");
                }
            }
            g_rt.setRow(null);
            try g_buf.appendSlice(alloc, "]}");
        },
        .text => |t| {
            try g_buf.appendSlice(alloc, "{\"t\":\"text\",\"c\":\"");
            const slot_val = (g_rt.resolveSlot(id, .text) catch types.Val{ .str = t }) orelse types.Val{ .str = t };
            if (slot_val == .str) {
                try escapeJson(alloc, slot_val.str);
            } else if (slot_val == .int) {
                var tmp: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&tmp, "{d}", .{slot_val.int}) catch "0";
                try g_buf.appendSlice(alloc, s);
            }
            try g_buf.appendSlice(alloc, "\"}");
        },
        .button => |b| {
            try g_buf.appendSlice(alloc, "{\"t\":\"button\",\"l\":\"");
            try escapeJson(alloc, b.label);
            try g_buf.appendSlice(alloc, "\",\"a\":");
            try serializeAction(alloc, b.act);
            try g_buf.appendSlice(alloc, "}");
        },
        .input => |inp| {
            try g_buf.appendSlice(alloc, "{\"t\":\"input\",\"cell\":\"");
            try g_buf.appendSlice(alloc, inp.cell);
            try g_buf.appendSlice(alloc, "\",\"v\":\"");
            const cur = (g_rt.cellValue(inp.cell) catch types.Val{ .str = "" }) orelse types.Val{ .str = "" };
            if (cur == .str) try escapeJson(alloc, cur.str);
            try g_buf.appendSlice(alloc, "\",\"p\":\"");
            try escapeJson(alloc, inp.placeholder);
            try g_buf.appendSlice(alloc, "\"}");
        },
        .img => |im| {
            try g_buf.appendSlice(alloc, "{\"t\":\"img\",\"src\":\"");
            try escapeJson(alloc, im.src);
            try g_buf.appendSlice(alloc, "\"}");
        },
        .checkout => |co| {
            try g_buf.appendSlice(alloc, "{\"t\":\"checkout\",\"l\":\"");
            try escapeJson(alloc, co.label);
            try g_buf.appendSlice(alloc, "\"}");
        },
    }
}

fn serializeKids(alloc: std.mem.Allocator, kids: []const types.ChildEntry) error{OutOfMemory}!void {
    for (kids, 0..) |c, i| {
        if (i > 0) try g_buf.append(alloc, ',');
        try serializeKind(alloc, c.k, c.id, false);
    }
}

fn serializeAction(alloc: std.mem.Allocator, action: types.ActionData) error{OutOfMemory}!void {
    switch (action) {
        .incr => |id| {
            try g_buf.appendSlice(alloc, "{\"type\":\"incr\",\"cell\":\"");
            try g_buf.appendSlice(alloc, id);
            try g_buf.appendSlice(alloc, "\"}");
        },
        .toggle => |p| {
            try g_buf.appendSlice(alloc, "{\"type\":\"toggle\",\"root\":\"");
            try g_buf.appendSlice(alloc, p.root);
            try g_buf.appendSlice(alloc, "\"}");
        },
        .set => |s| {
            try g_buf.appendSlice(alloc, "{\"type\":\"set\",\"cell\":\"");
            try g_buf.appendSlice(alloc, s.cell);
            try g_buf.appendSlice(alloc, "\",\"value\":");
            try serializeVal(alloc, s.to);
            try g_buf.appendSlice(alloc, "}");
        },
        .append => |a| {
            try g_buf.appendSlice(alloc, "{\"type\":\"append\",\"list\":\"");
            try g_buf.appendSlice(alloc, a.list);
            try g_buf.appendSlice(alloc, "\",\"fields\":[");
            for (a.fields, 0..) |f, i| {
                if (i > 0) try g_buf.append(alloc, ',');
                try g_buf.appendSlice(alloc, "{\"name\":\"");
                try g_buf.appendSlice(alloc, f.name);
                try g_buf.appendSlice(alloc, "\",\"value\":");
                const v = g_rt.eval(f.from) catch types.Val{ .int = 0 };
                try serializeVal(alloc, v);
                try g_buf.appendSlice(alloc, "}");
            }
            try g_buf.appendSlice(alloc, "]}");
        },
        .drop => |d| {
            try g_buf.appendSlice(alloc, "{\"type\":\"drop\",\"list\":\"");
            try g_buf.appendSlice(alloc, d.list);
            try g_buf.appendSlice(alloc, "\",\"key\":");
            const v = g_rt.eval(d.key) catch types.Val{ .str = "" };
            try serializeVal(alloc, v);
            try g_buf.appendSlice(alloc, "}");
        },
        .patch => |p| {
            try g_buf.appendSlice(alloc, "{\"type\":\"patch\",\"root\":\"");
            try g_buf.appendSlice(alloc, p.path.root);
            try g_buf.appendSlice(alloc, "\"}");
        },
        .move => {
            try g_buf.appendSlice(alloc, "{\"type\":\"move\"}");
        },
    }
}

fn serializeVal(alloc: std.mem.Allocator, v: types.Val) error{OutOfMemory}!void {
    switch (v) {
        .int => |n| {
            var tmp: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{n}) catch "0";
            try g_buf.appendSlice(alloc, s);
        },
        .str => |s| {
            try g_buf.append(alloc, '"');
            try escapeJson(alloc, s);
            try g_buf.append(alloc, '"');
        },
        .bool => |b| {
            try g_buf.appendSlice(alloc, if (b) "true" else "false");
        },
        .list => {
            try g_buf.appendSlice(alloc, "[]");
        },
        .rec => {
            try g_buf.appendSlice(alloc, "{}");
        },
    }
}

fn escapeJson(alloc: std.mem.Allocator, s: []const u8) error{OutOfMemory}!void {
    for (s) |c| {
        switch (c) {
            '"' => try g_buf.appendSlice(alloc, "\\\""),
            '\\' => try g_buf.appendSlice(alloc, "\\\\"),
            '\n' => try g_buf.appendSlice(alloc, "\\n"),
            '\r' => try g_buf.appendSlice(alloc, "\\r"),
            '\t' => try g_buf.appendSlice(alloc, "\\t"),
            else => try g_buf.append(alloc, c),
        }
    }
}

// ---------------------------------------------------------------------------
// Action parser
// ---------------------------------------------------------------------------

fn parseAndApply(action_json: std.json.Value) !void {
    const obj = action_json.object;
    const type_str = obj.get("type").?.string;

    if (std.mem.eql(u8, type_str, "incr")) {
        const cell = obj.get("cell").?.string;
        try g_rt.apply(.{ .incr = cell });
    } else if (std.mem.eql(u8, type_str, "set")) {
        const cell = obj.get("cell").?.string;
        const val = try jsonToVal(obj.get("value").?);
        try g_rt.apply(.{ .set = .{ .cell = cell, .to = val } });
    } else if (std.mem.eql(u8, type_str, "append")) {
        const list = obj.get("list").?.string;
        const fields_json = obj.get("fields").?.array;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var fields = try a.alloc(types.AField, fields_json.items.len);
        for (fields_json.items, 0..) |f, i| {
            const name = f.object.get("name").?.string;
            const val = try jsonToVal(f.object.get("value").?);
            const from = try a.create(types.Expr);
            from.* = .{ .lit = val };
            fields[i] = .{ .name = name, .from = from };
        }
        try g_rt.apply(.{ .append = .{ .list = list, .seq = "", .fields = fields } });
    } else if (std.mem.eql(u8, type_str, "drop")) {
        const list = obj.get("list").?.string;
        const key_val = try jsonToVal(obj.get("key").?);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const key_expr = try a.create(types.Expr);
        key_expr.* = .{ .lit = key_val };
        try g_rt.apply(.{ .drop = .{ .list = list, .key = key_expr } });
    }
}

fn jsonToVal(v: std.json.Value) !types.Val {
    return switch (v) {
        .integer => |n| types.Val{ .int = n },
        .string => |s| types.Val{ .str = s },
        .bool => |b| types.Val{ .bool = b },
        .null => types.Val{ .bool = false },
        else => types.Val{ .str = "" },
    };
}
