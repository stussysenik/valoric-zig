//! Demo application, defined entirely in the IR.
//! A counter plus a todo list — exercises stack, text, button, input, each,
//! and the full action set (incr, append, drop). Built programmatically so
//! the canvas has something real to render on first run.

const std = @import("std");
pub const ir = @import("ir");
const types = ir.types;

fn allocExpr(alloc: std.mem.Allocator, e: types.Expr) !*types.Expr {
    const p = try alloc.create(types.Expr);
    p.* = e;
    return p;
}

/// Build the demo App in a fresh arena backed by `alloc`.
pub fn build(alloc: std.mem.Allocator) !types.App {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    // --- Cells -------------------------------------------------------------
    // counter : int = 0
    // input   : str = ""
    // todos   : list<rec{key, label, done}> = []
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

    // --- Actions -----------------------------------------------------------
    const act_incr = types.ActionData{ .incr = "counter" };

    const af_key = try allocExpr(a, types.Expr{ .cell = "counter" });
    const af_label = try allocExpr(a, types.Expr{ .cell = "input" });
    const af_done = try allocExpr(a, types.Expr{ .lit = .{ .bool = false } });
    const append_fields = try a.alloc(types.AField, 3);
    append_fields[0] = .{ .name = "key", .from = af_key };
    append_fields[1] = .{ .name = "label", .from = af_label };
    append_fields[2] = .{ .name = "done", .from = af_done };
    const act_add = types.ActionData{ .append = .{ .list = "todos", .seq = "", .fields = append_fields } };

    const drop_key = try allocExpr(a, types.Expr{ .field = "key" });
    const act_drop = types.ActionData{ .drop = .{ .list = "todos", .key = drop_key } };

    // --- Node tree ---------------------------------------------------------
    // screen > stack v [ title, counter_row, input_row, each todos [ item_row ] ]
    const title = types.NodeKind{ .text = "Valoric Demo" };

    const btn_dec = types.NodeKind{ .button = .{ .label = "-", .act = act_incr } };
    const counter_text = types.NodeKind{ .text = "0" };
    const btn_inc = types.NodeKind{ .button = .{ .label = "+", .act = act_incr } };
    const counter_row = types.NodeKind{ .stack = .{
        .dir = .h,
        .gap = .within_group,
        .kids = try a.alloc(types.ChildEntry, 3),
    } };
    counter_row.stack.kids[0] = .{ .id = "bd", .pos = "0", .k = btn_dec };
    counter_row.stack.kids[1] = .{ .id = "ct", .pos = "1", .k = counter_text };
    counter_row.stack.kids[2] = .{ .id = "bi", .pos = "2", .k = btn_inc };

    const input_field = types.NodeKind{ .input = .{ .cell = "input", .placeholder = "new todo" } };
    const btn_add = types.NodeKind{ .button = .{ .label = "Add", .act = act_add } };
    const input_row = types.NodeKind{ .stack = .{
        .dir = .h,
        .gap = .within_group,
        .kids = try a.alloc(types.ChildEntry, 2),
    } };
    input_row.stack.kids[0] = .{ .id = "nf", .pos = "0", .k = input_field };
    input_row.stack.kids[1] = .{ .id = "ba", .pos = "1", .k = btn_add };

    const del_btn = types.NodeKind{ .button = .{ .label = "x", .act = act_drop } };
    const label_text = types.NodeKind{ .text = "" };
    const item_row = types.NodeKind{ .stack = .{
        .dir = .h,
        .gap = .within_group,
        .kids = try a.alloc(types.ChildEntry, 2),
    } };
    item_row.stack.kids[0] = .{ .id = "dx", .pos = "0", .k = del_btn };
    item_row.stack.kids[1] = .{ .id = "lb", .pos = "1", .k = label_text };

    const each_node = types.NodeKind{ .each = .{ .src = "todos", .kids = try a.alloc(types.ChildEntry, 1) } };
    each_node.each.kids[0] = .{ .id = "ir", .pos = "0", .k = item_row };

    const root = types.NodeKind{ .screen = .{ .at = "", .kids = try a.alloc(types.ChildEntry, 4) } };
    root.screen.kids[0] = .{ .id = "t", .pos = "0", .k = title, .role = .head };
    root.screen.kids[1] = .{ .id = "cr", .pos = "1", .k = counter_row };
    root.screen.kids[2] = .{ .id = "ir", .pos = "2", .k = input_row };
    root.screen.kids[3] = .{ .id = "ea", .pos = "3", .k = each_node };

    // --- Edges -------------------------------------------------------------
    // counter display: text slot of "ct" = show-int(counter)
    // todo label:      text slot of "lb" = id-str(this.label)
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
