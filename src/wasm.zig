const std = @import("std");
const ir = @import("ir");
const types = ir.types;
const runtime = ir.runtime;

// Simple bump allocator using WASM memory directly (no WASI)
var bump_ptr: usize = 0;
const BUMP_CAP = 1024 * 1024; // 1MB

fn wasmAlloc(len: usize) ?[*]u8 {
    const aligned = (len + 15) & ~15;
    if (bump_ptr + aligned > BUMP_CAP) {
        // Grow memory if needed
        const page_size = 64 * 1024;
        const pages_needed = (aligned + page_size - 1) / page_size;
        const prev = @wasmMemoryGrow(0, pages_needed);
        if (prev == @as(usize, @bitCast(@as(isize, -1)))) return null;
        // Memory grew, but we need to update our tracking
        // For simplicity, just use a larger capacity
        return null;
    }
    const ptr = bump_ptr;
    bump_ptr += aligned;
    return @ptrCast(@alignCast(ptr));
}

// Custom allocator interface
const WasmAllocator = struct {
    pub fn alloc(self: *anyopaque, len: usize, ptr_align: u8, ret_addr: usize) std.mem.Allocator.Error![]u8 {
        _ = self; _ = ptr_align; _ = ret_addr;
        const ptr = wasmAlloc(len) catch return std.mem.Allocator.Error.OutOfMemory;
        return @as([*]u8, @ptrCast(@alignCast(ptr)))[0..len];
    }

    pub fn resize(self: *anyopaque, buf: []u8, buf_align: u8, new_len: usize, ret_addr: usize) std.mem.Allocator.Error!usize {
        _ = self; _ = buf_align; _ = ret_addr;
        if (new_len <= buf.len) return new_len;
        return std.mem.Allocator.Error.OutOfMemory;
    }

    pub fn free(self: *anyopaque, buf: []u8, buf_align: u8, ret_addr: usize) void {
        _ = self; _ = buf; _ = buf_align; _ = ret_addr;
        // Bump allocator doesn't free
    }
};

var wasm_alloc = WasmAllocator{};
var allocator = std.mem.Allocator{
    .ptr = undefined,
    .vtable = &.{
        .alloc = @ptrCast(&WasmAllocator.alloc),
        .resize = @ptrCast(&WasmAllocator.resize),
        .free = @ptrCast(&WasmAllocator.free),
    },
};

export fn wasm_malloc(size: usize) ?*anyopaque {
    const slice = allocator.alloc(u8, size) catch return null;
    return @ptrCast(slice.ptr);
}

export fn wasm_free(ptr: ?*anyopaque, len: usize) void {
    if (ptr) |p| {
        const bytes = @as([*]u8, @ptrCast(p))[0..len];
        allocator.free(bytes);
    }
}

export fn free_string(ptr: [*:0]const u8) void {
    const len = std.mem.len(ptr);
    allocator.free(ptr[0..len]);
}

fn buildDemo(alloc: std.mem.Allocator) !types.App {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const rec_fs = try a.alloc(types.Field, 3);
    rec_fs[0] = .{ .name = "key", .ty = .str };
    rec_fs[1] = .{ .name = "label", .ty = .str };
    rec_fs[2] = .{ .name = "done", .ty = .bool };
    const todo_ty = types.Ty{ .rec = rec_fs };
    const todo_ptr = try a.create(types.Ty);
    todo_ptr.* = todo_ty;
    const todos_ty = types.Ty{ .list = todo_ptr };

    const cells = try a.alloc(types.Cell, 3);
    cells[0] = .{ .id = "counter", .ty = .int, .init = .{ .int = 0 } };
    cells[1] = .{ .id = "input", .ty = .str, .init = .{ .str = "" } };
    cells[2] = .{ .id = "todos", .ty = todos_ty, .init = .{ .list = .{ .of = todo_ty, .items = &[_]types.Val{} } } };

    const act_incr = types.ActionData{ .incr = "counter" };

    const af_key_blue = try a.create(types.Expr);
    af_key_blue.* = .{ .cell = "counter" };
    const af_label = try a.create(types.Expr);
    af_label.* = .{ .cell = "input" };
    const af_done = try a.create(types.Expr);
    af_done.* = .{ .lit = .{ .bool = false } };
    const append_fields = try a.alloc(types.AField, 3);
    append_fields[0] = .{ .name = "key", .from = af_key_blue };
    append_fields[1] = .{ .name = "label", .from = af_label };
    append_fields[2] = .{ .name = "done", .from = af_done };
    const act_add = types.ActionData{ .append = .{ .list = "todos", .seq = "", .fields = append_fields } };

    const drop_key = try a.create(types.Expr);
    drop_key.* = .{ .field = "key" };
    const act_drop = types.ActionData{ .drop = .{ .list = "todos", .key = drop_key } };

    const title = types.NodeKind{ .text = "Valoric Demo" };
    const btn_dec = types.NodeKind{ .button = .{ .label = "-", .act = act_incr } };
    const counter_text = types.NodeKind{ .text = "0" };
    const btn_inc = types.NodeKind{ .button = .{ .label = "+", .act = act_incr } };
    const counter_row = types.NodeKind{ .stack = .{ .dir = .h, .gap = .within_group, .kids = try a.alloc(types.ChildEntry, 3) } };
    counter_row.stack.kids[0] = .{ .id = "bd", .pos = "0", .k = btn_dec };
    counter_row.stack.kids[1] = .{ .id = "ct", .pos = "1", .k = counter_text };
    counter_row.stack.kids[2] = .{ .id = "bi", .pos = "2", .k = btn_inc };

    const input_field = types.NodeKind{ .input = .{ .cell = "input", .placeholder = "new todo" } };
    const btn_add = types.NodeKind{ .button = .{ .label = "Add", .act = act_add } };
    const input_row = types.NodeKind{ .stack = .{ .dir = .h, .gap = .within_group, .kids = try a.alloc(types.ChildEntry, 2) } };
    input_row.stack.kids[0] = .{ .id = "nf", .pos = "0", .k = input_field };
    input_row.stack.kids[1] = .{ .id = "ba", .pos = "1", .k = btn_add };

    const del_btn = types.NodeKind{ .button = .{ .label = "x", .act = act_drop } };
    const label_text = types.NodeKind{ .text = "" };
    const item_row = types.NodeKind{ .stack = .{ .dir = .h, .gap = .within_group, .kids = try a.alloc(types.ChildEntry, 2) } };
    item_row.stack.kids[0] = .{ .id = "dx", .pos = "0", .k = del_btn };
    item_row.stack.kids[1] = .{ .id = "lb", .pos = "1", .k = label_text };

    const each_node = types.NodeKind{ .each = .{ .src = "todos", .kids = try a.alloc(types.ChildEntry, 1) } };
    each_node.each.kids[0] = .{ .id = "ir", .pos = "0", .k = item_row };

    const root = types.NodeKind{ .screen = .{ .at = "", .kids = try a.alloc(types.ChildEntry, 4) } };
    root.screen.kids[0] = .{ .id = "t", .pos = "0", .k = title, .role = .head };
    root.screen.kids[1] = .{ .id = "cr", .pos = "1", .k = counter_row };
    root.screen.kids[2] = .{ .id = "ir", .pos = "2", .k = input_row };
    root.screen.kids[3] = .{ .id = "ea", .pos = "3", .k = each_node };

    const edges = try a.alloc(types.EdgeData, 2);
    edges[0] = .{ .src = .{ .cell = "counter" }, .f = .show_int, .dst = "ct", .slot = .text };
    edges[1] = .{ .src = .{ .field = "label" }, .f = .id_str, .dst = "lb", .slot = .text };

    return types.App{
        .v = 0,
        .cells = cells,
        .edges = edges,
        .root = .{ .id = "root", .k = root },
        .clock = null,
        .arena = arena,
    };
}

var app: ?types.App = null;
var rt: ?runtime.Runtime = null;

fn ensure_app() bool {
    if (app == null) {
        const a = buildDemo(allocator) catch return false;
        app = a;
        rt = runtime.Runtime.init(&a, allocator);
    }
    return true;
}

var json_buf: [32 * 1024]u8 = undefined;
var json_pos: usize = 0;

fn jsonReset() void { json_pos = 0; }

fn jsonWrite(s: []const u8) void {
    const n = @min(s.len, json_buf.len - json_pos);
    @memcpy(json_buf[json_pos..][0..n], s[0..n]);
    json_pos += n;
}

fn jsonWriteChar(c: u8) void {
    if (json_pos < json_buf.len) {
        json_buf[json_pos] = c;
        json_pos += 1;
    }
}

fn jsonWriteInt(n: i64) void {
    const s = std.fmt.allocPrint(allocator, "{d}", .{n}) catch return;
    defer allocator.free(s);
    jsonWrite(s);
}

fn jsonWriteString(s: []const u8) void {
    jsonWriteChar('"');
    for (s) |c| {
        switch (c) {
            '"' => jsonWrite("\\\""),
            '\\' => jsonWrite("\\\\"),
            '\n' => jsonWrite("\\n"),
            '\r' => jsonWrite("\\r"),
            '\t' => jsonWrite("\\t"),
            else => {
                if (std.ascii.isControl(c)) {
                    const esc = std.fmt.allocPrint(allocator, "\\u{x:04}", .{c}) catch return;
                    defer allocator.free(esc);
                    jsonWrite(esc);
                } else {
                    jsonWriteChar(c);
                }
            },
        }
    }
    jsonWriteChar('"');
}

fn jsonResult() [*:0]const u8 {
    if (json_pos < json_buf.len) {
        json_buf[json_pos] = 0;
    } else {
        json_buf[json_buf.len - 1] = 0;
    }
    return @ptrCast(&json_buf[0]);
}

fn serialize_state() [*:0]const u8 {
    const r = &rt.?;
    jsonReset();
    jsonWrite("{");
    jsonWrite("\"counter\":");
    const counter = r.cellValue("counter") catch null;
    if (counter) |v| {
        if (v == .int) jsonWriteInt(v.int) else jsonWrite("0");
    } else jsonWrite("0");
    jsonWrite(",\"input\":");
    const input = r.cellValue("input") catch null;
    if (input) |v| {
        if (v == .str) jsonWriteString(v.str) else jsonWrite("\"\"");
    } else jsonWrite("\"\"");
    jsonWrite(",\"todos\":[");
    const todos = r.cellValue("todos") catch null;
    if (todos) |v| {
        if (v == .list) {
            for (v.list.items, 0..) |item, i| {
                if (i > 0) jsonWriteChar(',');
                jsonWrite("{");
                if (item == .rec) {
                    const key = item.rec.get("key");
                    jsonWrite("\"key\":");
                    if (key) |k| {
                        if (k == .str) jsonWriteString(k.str) else jsonWrite("\"\"");
                    } else jsonWrite("\"\"");
                    const label = item.rec.get("label");
                    jsonWrite(",\"label\":");
                    if (label) |l| {
                        if (l == .str) jsonWriteString(l.str) else jsonWrite("\"\"");
                    } else jsonWrite("\"\"");
                    const done = item.rec.get("done");
                    jsonWrite(",\"done\":");
                    if (done) |d| {
                        if (d == .bool) jsonWrite(if (d.bool) "true" else "false") else jsonWrite("false");
                    } else jsonWrite("false");
                }
                jsonWrite("}");
            }
        }
    }
    jsonWrite("]}");
    return jsonResult();
}

fn build_demo() [*:0]const u8 {
    if (!ensure_app()) return "&\"null\"[0]";
    return serialize_state();
}

fn apply_action(action_ptr: [*]const u8, action_len: usize) [*:0]const u8 {
    if (!ensure_app()) return "&\"null\"[0]";
    const action = action_ptr[0..action_len];
    const r = &rt.?;
    if (std.mem.eql(u8, action, "increment")) {
        r.apply(.{ .incr = "counter" }) catch {};
    } else if (std.mem.eql(u8, action, "decrement")) {
        const cur = (r.cellValue("counter") catch null) orelse types.Val{ .int = 0 };
        const n = if (cur == .int) cur.int else 0;
        r.apply(.{ .set = .{ .cell = "counter", .to = .{ .int = n - 1 } } }) catch {};
    } else if (std.mem.startsWith(u8, action, "add_todo:")) {
        const label = action["add_todo:".len..];
        if (label.len > 0) {
            r.apply(.{ .set = .{ .cell = "input", .to = .{ .str = label } } }) catch {};
            const counter_val = (r.cellValue("counter") catch null) orelse types.Val{ .int = 0 };
            const key_str = if (counter_val == .int) std.fmt.allocPrint(allocator, "{d}", .{counter_val.int}) catch "" else "";
            defer allocator.free(key_str);
            const af_key = allocator.create(types.Expr) catch return "&\"null\"[0]";
            af_key.* = .{ .cell = "counter" };
            const af_label2 = allocator.create(types.Expr) catch return "&\"null\"[0]";
            af_label2.* = .{ .cell = "input" };
            const af_done2 = allocator.create(types.Expr) catch return "&\"null\"[0]";
            af_done2.* = .{ .lit = .{ .bool = false } };
            var fields = [_]types.AField{
                .{ .name = "key", .from = af_key },
                .{ .name = "label", .from = af_label2 },
                .{ .name = "done", .from = af_done2 },
            };
            r.apply(.{ .append = .{ .list = "todos", .seq = "", .fields = &fields } }) catch {};
        }
    } else if (std.mem.startsWith(u8, action, "drop:")) {
        const key = action["drop:".len..];
        if (key.len > 0) {
            const dk = allocator.create(types.Expr) catch return "&\"null\"[0]";
            dk.* = .{ .lit = .{ .str = key } };
            r.apply(.{ .drop = .{ .list = "todos", .key = dk } }) catch {};
        }
    } else if (std.mem.eql(u8, action, "clear_input")) {
        r.apply(.{ .set = .{ .cell = "input", .to = .{ .str = "" } } }) catch {};
    }
    return serialize_state();
}

fn reset_demo() [*:0]const u8 {
    if (app) |*a| a.deinit();
    if (rt) |*r| r.deinit();
    app = null;
    rt = null;
    if (!ensure_app()) return "&\"null\"[0]";
    return serialize_state();
}

comptime {
    @export(&build_demo, .{ .name = "build_demo", .linkage = .strong });
    @export(&apply_action, .{ .name = "apply_action", .linkage = .strong });
    @export(&reset_demo, .{ .name = "reset_demo", .linkage = .strong });
    @export(&wasm_malloc, .{ .name = "wasm_malloc", .linkage = .strong });
    @export(&wasm_free, .{ .name = "wasm_free", .linkage = .strong });
    @export(&free_string, .{ .name = "free_string", .linkage = .strong });
}
