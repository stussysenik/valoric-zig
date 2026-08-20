//! Pure IR runtime — execute an App.
//! No platform dependencies, no rendering. The runtime is the bridge between
//! the pure IR and any surface (canvas, web, codegen). It owns the cell state,
//! evaluates derived cells through their `from` expressions, and applies actions.
//!
//! Model: `values` holds the ground-truth state (what actions write). A cell
//! whose `from` is non-nil is *derived* — its value is always recomputed from
//! `values` via eval. This is the spreadsheet analogy: edges + from-exprs are
//! the formula graph, actions are the user typing into cells.

const std = @import("std");
const mem = std.mem;
const types = @import("types.zig");
const engine = @import("engine.zig");

/// Ground-truth cell state plus the eval scratch arena. The runtime does not
/// own the App definition (it borrows it); it owns the mutable values.
pub const Runtime = struct {
    app: *const types.App,
    values: std.StringHashMap(types.Val),
    scratch: std.heap.ArenaAllocator,
    row: ?types.Val,

    pub fn init(app: *const types.App, alloc: mem.Allocator) Runtime {
        return .{
            .app = app,
            .values = std.StringHashMap(types.Val).init(alloc),
            .scratch = std.heap.ArenaAllocator.init(alloc),
            .row = null,
        };
    }

    pub fn deinit(self: *Runtime) void {
        var it = self.values.iterator();
        while (it.next()) |entry| deinitVal(entry.value_ptr.*, self.values.allocator);
        self.values.deinit();
        self.scratch.deinit();
    }

    /// Store a value, deep-freeing any previous value for the same cell. Val is
    /// a heap-owning union (list items, rec maps); a plain put would leak the
    /// old contents on every set/incr/patch.
    fn setValue(self: *Runtime, key: types.CellId, val: types.Val) !void {
        if (self.values.fetchRemove(key)) |kv| {
            // fetchRemove yields the map's owned duped key plus the old value;
            // free both — the value recursively, the key directly.
            deinitVal(kv.value, self.values.allocator);
            self.values.allocator.free(kv.key);
        }
        try self.values.put(key, val);
    }

    /// Reset the per-frame scratch arena. Call once per evaluation pass so the
    /// temporaries from the last pass don't accumulate.
    pub fn beginPass(self: *Runtime) void {
        self.scratch.deinit();
        self.scratch = std.heap.ArenaAllocator.init(self.values.allocator);
    }

    // --- Cell lookup -------------------------------------------------------

    fn cellById(self: *Runtime, id: types.CellId) ?*const types.Cell {
        for (self.app.cells) |*c| if (mem.eql(u8, c.id, id)) return c;
        return null;
    }

    /// The current value of a cell: derived cells evaluate their `from`
    /// expression against the ground state; plain cells read the map (or init).
    pub fn cellValue(self: *Runtime, id: types.CellId) !?types.Val {
        const c = self.cellById(id) orelse return null;
        if (c.from) |from| {
            const v = try self.eval(from);
            return v;
        }
        const got = self.values.get(id);
        if (got) |v| return v;
        if (c.init) |initial| return initial;
        return null;
    }

    // --- Evaluation ---------------------------------------------------------

    pub fn eval(self: *Runtime, x: *const types.Expr) !types.Val {
        const ctx = self.evalCtx();
        return engine.eval(x, ctx, self.scratch.allocator());
    }

    pub fn evalRoot(self: *Runtime, x: types.Expr) !types.Val {
        return self.eval(&x);
    }

    fn evalCtx(self: *Runtime) engine.EvalCtx {
        return .{
            .cell_fn = &cellFn,
            .field_fn = &fieldFn,
            .handle = @ptrCast(@constCast(self)),
        };
    }

    fn cellFn(handle: *anyopaque, id: types.CellId) ?types.Val {
        const self: *Runtime = @ptrCast(@alignCast(handle));
        return self.cellValue(id) catch null;
    }

    fn fieldFn(handle: *anyopaque, name: []const u8) ?types.Val {
        const self: *Runtime = @ptrCast(@alignCast(handle));
        const r = self.row orelse return null;
        return switch (r) {
            .rec => |m| m.get(name),
            else => null,
        };
    }

    /// Set the current row (the `this row` binding) for field lookups. Used by
    /// the `each` renderer to give children access to the row they render.
    pub fn setRow(self: *Runtime, row: ?types.Val) void {
        self.row = row;
    }

    /// Resolve what a node's slot currently displays, by finding the edge that
    /// targets it and evaluating (fn source). Returns null when no edge fills
    /// that slot — the renderer then falls back to the node's static content.
    pub fn resolveSlot(self: *Runtime, node_id: types.NodeId, slot: types.Slot) !?types.Val {
        for (self.app.edges) |e| {
            if (!std.mem.eql(u8, e.dst, node_id) or e.slot != slot) continue;
            const src = switch (e.src) {
                .cell => |id| try self.cellValue(id),
                .field => |name| if (self.row) |r| switch (r) {
                    .rec => |m| m.get(name),
                    else => null,
                } else null,
            };
            if (src == null) continue;
            return try engine.apply(e.f, src.?, self.scratch.allocator());
        }
        return null;
    }

    // --- Actions ------------------------------------------------------------

    pub fn apply(self: *Runtime, act: types.ActionData) !void {
        switch (act) {
            .set => |s| {
                try self.setValue(s.cell, try engine.copyVal(s.to, self.values.allocator));
            },
            .toggle => |p| {
                const cur = self.resolvePath(p.root, p.steps) orelse return;
                if (cur == .bool) {
                    const newv = types.Val{ .bool = !cur.bool };
                    try self.patchPath(p.root, p.steps, newv);
                }
            },
            .incr => |id| {
                const cur = (try self.cellValue(id)) orelse types.Val{ .int = 0 };
                const n = if (cur == .int) cur.int else 0;
                try self.values.put(id, .{ .int = n + 1 });
            },
            .append => |a| {
                const list = (try self.cellValue(a.list)) orelse types.Val{ .list = .{ .of = .{ .rec = &[_]types.Field{} }, .items = &[_]types.Val{} } };
                if (list != .list) return;
                var fields = std.StringHashMap(types.Val).init(self.values.allocator);
                errdefer fields.deinit();
                for (a.fields) |f| {
                    const v = try self.eval(f.from);
                    try fields.put(f.name, v);
                }
                // Move the map into the item: the item now owns it. A plain
                // `defer fields.deinit()` would free the buckets out from under
                // the stored record, leaving drop/read dangling.
                const item = types.Val{ .rec = fields };
                const old = list.list.items;
                var items = try self.values.allocator.alloc(types.Val, old.len + 1);
                @memcpy(items[0..old.len], old);
                items[old.len] = item;
                try self.values.put(a.list, .{ .list = .{ .of = list.list.of, .items = items } });
            },
            .drop => |d| {
                const list = (try self.cellValue(d.list)) orelse return;
                if (list != .list) return;
                const key = try self.eval(d.key);
                const old = list.list.items;
                var out = std.ArrayList(types.Val).empty;
                defer out.deinit(self.values.allocator);
                for (old) |it| {
                    if (it == .rec) {
                        const kk = it.rec.get("key");
                        if (kk != null and (kk.? == .str) and key == .str and mem.eql(u8, kk.?.str, key.str)) continue;
                    }
                    try out.append(self.values.allocator, it);
                }
                const items = try out.toOwnedSlice(self.values.allocator);
                try self.values.put(d.list, .{ .list = .{ .of = list.list.of, .items = items } });
            },
            .patch => |p| {
                try self.patchPath(p.path.root, p.path.steps, p.to);
            },
            .move => {
                // Reordering is a no-op for surfaces that re-derive order from
                // the list; tracked here for completeness.
            },
        }
    }

    /// Recursively free the heap a Val owns. list items and rec maps (with their
    /// duped keys) are owned; str is an alias (copyVal does not duplicate it)
    /// and is left alone.
    fn deinitVal(v: types.Val, alloc: mem.Allocator) void {
        switch (v) {
            .list => |l| {
                for (l.items) |item| deinitVal(item, alloc);
                alloc.free(l.items);
            },
            .rec => |m| {
                var it = m.iterator();
                while (it.next()) |entry| {
                    deinitVal(entry.value_ptr.*, alloc);
                    alloc.free(entry.key_ptr.*);
                }
                // m is a const capture (v came by value); copy into a mutable
                // local so deinit can take its address.
                var map = m;
                map.deinit();
            },
            .int, .str, .bool => {},
        }
    }

    fn resolvePath(self: *Runtime, root: types.CellId, steps: []const types.Step) ?types.Val {
        const base = self.cellValue(root) catch null;
        if (base == null) return null;
        return engine.resolve(base.?, steps);
    }

    fn patchPath(self: *Runtime, root: types.CellId, steps: []const types.Step, to: types.Val) !void {
        const base = (try self.cellValue(root)) orelse return;
        const patched = try engine.patchIn(base, steps, to, self.values.allocator);
        if (patched) |p| try self.setValue(root, p);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testApp(alloc: mem.Allocator, cells: []const types.Cell, root: types.Node) types.App {
    var arena = std.heap.ArenaAllocator.init(alloc);
    const copy = arena.allocator().dupe(types.Cell, cells) catch unreachable;
    return types.App{
        .cells = copy,
        .edges = &[_]types.EdgeData{},
        .root = root,
        .arena = arena,
    };
}

test "runtime: plain cell reads init then value" {
    const cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 5 } },
    };
    var app = testApp(testing.allocator, &cells, .{ .id = "r", .k = .{ .text = "" } });
    defer app.deinit();
    var rt = Runtime.init(&app, testing.allocator);
    defer rt.deinit();

    try testing.expectEqual(@as(i64, 5), (try rt.cellValue("n")).?.int);

    try rt.apply(.{ .set = .{ .cell = "n", .to = .{ .int = 99 } } });
    try testing.expectEqual(@as(i64, 99), (try rt.cellValue("n")).?.int);
}

test "runtime: incr and toggle" {
    const cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 0 } },
        .{ .id = "on", .ty = .bool, .init = .{ .bool = false } },
    };
    var app = testApp(testing.allocator, &cells, .{ .id = "r", .k = .{ .text = "" } });
    defer app.deinit();
    var rt = Runtime.init(&app, testing.allocator);
    defer rt.deinit();

    try rt.apply(.{ .incr = "n" });
    try rt.apply(.{ .incr = "n" });
    try testing.expectEqual(@as(i64, 2), (try rt.cellValue("n")).?.int);

    try rt.apply(.{ .toggle = .{ .root = "on", .steps = &[_]types.Step{} } });
    try testing.expectEqual(true, (try rt.cellValue("on")).?.bool);
}

test "runtime: append + drop round-trip on a list cell" {
    var items_ty = types.Ty{ .rec = &[_]types.Field{ .{ .name = "key", .ty = .str }, .{ .name = "label", .ty = .str } } };
    const cells = [_]types.Cell{
        .{ .id = "items", .ty = .{ .list = &items_ty } },
    };
    var app = testApp(testing.allocator, &cells, .{ .id = "r", .k = .{ .text = "" } });
    defer app.deinit();
    var rt = Runtime.init(&app, testing.allocator);
    defer rt.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // append item key=a
    const fa = try alloc.create(types.Expr);
    fa.* = .{ .lit = .{ .str = "a" } };
    const fl = try alloc.create(types.Expr);
    fl.* = .{ .lit = .{ .str = "Apple" } };
    var fields = [2]types.AField{ .{ .name = "key", .from = fa }, .{ .name = "label", .from = fl } };
    try rt.apply(.{ .append = .{ .list = "items", .seq = "", .fields = &fields } });
    try testing.expectEqual(@as(usize, 1), (try rt.cellValue("items")).?.list.items.len);

    // drop it
    const dk = try alloc.create(types.Expr);
    dk.* = .{ .lit = .{ .str = "a" } };
    try rt.apply(.{ .drop = .{ .list = "items", .key = dk } });
    try testing.expectEqual(@as(usize, 0), (try rt.cellValue("items")).?.list.items.len);
}

test "runtime: derived cell evaluates from-expr" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 7 } },
        .{ .id = "d", .ty = .int },
    };
    // d = n + 3
    const l = try alloc.create(types.Expr);
    l.* = .{ .cell = "n" };
    const r = try alloc.create(types.Expr);
    r.* = .{ .lit = .{ .int = 3 } };
    const from = try alloc.create(types.Expr);
    from.* = .{ .bin = .{ .op = .add, .l = l, .r = r } };
    // point cell d at from (mutate the const copy)
    var cells_mut = cells;
    cells_mut[1].from = from;

    var app = testApp(testing.allocator, &cells_mut, .{ .id = "r", .k = .{ .text = "" } });
    defer app.deinit();
    var rt = Runtime.init(&app, testing.allocator);
    defer rt.deinit();

    try testing.expectEqual(@as(i64, 10), (try rt.cellValue("d")).?.int);
}
