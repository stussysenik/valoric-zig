//! Pure IR — the property graph.
//!
//! Cells are named, typed properties. A cell whose `from` is non-nil is
//! *derived*: it reads other cells through its derivation expression. Those
//! reads make the property graph implicit in the App; this module makes it
//! explicit and analyzable — dependency extraction, cycle detection, and a
//! topological evaluation order. Every downstream consumer (the runtime's
//! derived evaluation, codegen, the dogfooding loop) builds on this.

const std = @import("std");
const mem = std.mem;
const types = @import("types.zig");

/// One property's place in the graph: its id, type, whether it is derived,
/// its direct dependencies, and whether it carries an initial value.
pub const Property = struct {
    id: []const u8,
    ty: types.Ty,
    is_derived: bool,
    has_init: bool,
    deps: [][]const u8,
};

/// A queryable view of the App's property graph. Owns all its strings; call
/// `deinit` to release them.
pub const Graph = struct {
    alloc: mem.Allocator,
    props: std.StringHashMap(Property),

    pub fn init(alloc: mem.Allocator) Graph {
        return Graph{ .alloc = alloc, .props = std.StringHashMap(Property).init(alloc) };
    }

    pub fn deinit(self: *Graph) void {
        var it = self.props.iterator();
        while (it.next()) |entry| {
            const p = entry.value_ptr;
            for (p.deps) |dep| self.alloc.free(dep);
            self.alloc.free(p.deps);
            self.alloc.free(p.id);
        }
        self.props.deinit();
    }

    /// Build the graph from an App definition. For each cell, walks its `from`
    /// expression collecting every `.cell` reference as a direct dependency.
    pub fn build(app: *const types.App, alloc: mem.Allocator) !Graph {
        var g = Graph.init(alloc);
        errdefer g.deinit();
        for (app.cells) |c| {
            var reads = std.ArrayList([]const u8).empty;
            if (c.from) |from| {
                try collectCells(from, &reads, alloc);
            }
            const id = try alloc.dupe(u8, c.id);
            const prop = Property{
                .id = id,
                .ty = c.ty,
                .is_derived = c.from != null,
                .has_init = c.init != null,
                .deps = try reads.toOwnedSlice(alloc),
            };
            try g.props.put(id, prop);
        }
        return g;
    }

    pub fn property(self: *const Graph, id: []const u8) ?Property {
        return self.props.get(id);
    }

    /// Direct dependencies of a property — the cell ids its `from` reads.
    pub fn deps(self: *const Graph, id: []const u8) ?[][]const u8 {
        return self.props.get(id).?.deps;
    }

    /// All derived property ids, in an order safe for evaluation: every
    /// property appears after every property it (transitively) reads.
    /// Errors `Cycle` when a derived property depends on itself, directly or
    /// indirectly — the runtime would otherwise recurse forever.
    pub fn topoOrder(self: *const Graph) ![][]const u8 {
        var order = std.ArrayList([]const u8).empty;
        defer order.deinit(self.alloc);

        var states = std.StringHashMap(State).init(self.alloc);
        defer states.deinit();

        var it = self.props.iterator();
        while (it.next()) |entry| {
            try self.dfs(entry.value_ptr.*, &order, &states);
        }
        return order.toOwnedSlice(self.alloc);
    }

    /// Find a cycle, returning the ids along one circular dependency path (the
    /// last id repeats the first). Null when the graph is acyclic. Lets a
    /// surface report *which* properties are circular, not just that one exists.
    pub fn detectCycle(self: *const Graph) !?[][]const u8 {
        var states = std.StringHashMap(State).init(self.alloc);
        defer states.deinit();
        var path = std.ArrayList([]const u8).empty;
        defer path.deinit(self.alloc);

        var it = self.props.iterator();
        while (it.next()) |entry| {
            if (try self.cycleDfs(entry.value_ptr.*, &states, &path)) |cycle| {
                // cycle currently ends where it began; close the loop visibly.
                var out = std.ArrayList([]const u8).empty;
                defer out.deinit(self.alloc);
                for (cycle) |id| try out.append(self.alloc, try self.alloc.dupe(u8, id));
                try out.append(self.alloc, try self.alloc.dupe(u8, cycle[0]));
                const ids = try out.toOwnedSlice(self.alloc);
                return ids;
            }
        }
        return null;
    }

    /// Number of derived properties — the ones that must be recomputed.
    pub fn derivedCount(self: *const Graph) usize {
        var n: usize = 0;
        var it = self.props.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.is_derived) n += 1;
        }
        return n;
    }

    // --- internals ----------------------------------------------------------

    const State = enum { unvisited, visiting, visited };

    fn dfs(self: *const Graph, p: Property, order: *std.ArrayList([]const u8), states: *std.StringHashMap(State)) !void {
        const st = states.get(p.id) orelse .unvisited;
        if (st == .visited) return;
        if (st == .visiting) return error.Cycle;
        try states.put(p.id, .visiting);
        for (p.deps) |dep| {
            const dp = self.props.get(dep) orelse continue;
            try self.dfs(dp, order, states);
        }
        try states.put(p.id, .visited);
        try order.append(self.alloc, try self.alloc.dupe(u8, p.id));
    }

    fn cycleDfs(self: *const Graph, p: Property, states: *std.StringHashMap(State), path: *std.ArrayList([]const u8)) !?[]const []const u8 {
        const st = states.get(p.id) orelse .unvisited;
        if (st == .visited) return null;
        if (st == .visiting) return path.items;
        try states.put(p.id, .visiting);
        try path.append(self.alloc, p.id);
        for (p.deps) |dep| {
            const dp = self.props.get(dep) orelse continue;
            if (try self.cycleDfs(dp, states, path)) |c| return c;
        }
        _ = path.pop();
        try states.put(p.id, .visited);
        return null;
    }
};

/// Collect every cell id an expression reads, in left-to-right order, with
/// duplicates removed. A `.field` reference names a record field, not a cell,
/// so it is not collected.
fn collectCells(x: *const types.Expr, into: *std.ArrayList([]const u8), alloc: mem.Allocator) !void {
    switch (x.*) {
        .lit, .field => {},
        .cell => |c| {
            for (into.items) |existing| {
                if (mem.eql(u8, existing, c)) return;
            }
            try into.append(alloc, try alloc.dupe(u8, c));
        },
        .bin => |b| {
            try collectCells(b.l, into, alloc);
            try collectCells(b.r, into, alloc);
        },
        .func => |f| {
            try collectCells(f.of, into, alloc);
            const pred_to = switch (f.f) {
                .filter => |pred| pred.to,
                else => return,
            };
            try collectCells(pred_to, into, alloc);
        },
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testApp(alloc: mem.Allocator, cells: []const types.Cell) types.App {
    var arena = std.heap.ArenaAllocator.init(alloc);
    const copy = arena.allocator().dupe(types.Cell, cells) catch unreachable;
    return types.App{
        .cells = copy,
        .edges = &[_]types.EdgeData{},
        .root = .{ .id = "r", .k = .{ .text = "" } },
        .arena = arena,
    };
}

test "property: ground cells carry no deps" {
    const cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 5 } },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();

    const p = g.property("n").?;
    try testing.expect(!p.is_derived);
    try testing.expect(p.has_init);
    try testing.expectEqual(@as(usize, 0), p.deps.len);
}

test "property: derived cell lists its direct deps once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // d = n + 3
    const l = try alloc.create(types.Expr);
    l.* = .{ .cell = "n" };
    const r = try alloc.create(types.Expr);
    r.* = .{ .lit = .{ .int = 3 } };
    const from = try alloc.create(types.Expr);
    from.* = .{ .bin = .{ .op = .add, .l = l, .r = r } };
    var cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 1 } },
        .{ .id = "d", .ty = .int, .from = from },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();

    const p = g.property("d").?;
    try testing.expect(p.is_derived);
    try testing.expectEqual(@as(usize, 1), p.deps.len);
    try testing.expectEqualStrings("n", p.deps[0]);
}

test "property: topo order puts deps before dependents" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // d = n + 1 ; e = d * 2  =>  e depends on d depends on n
    const n = try alloc.create(types.Expr);
    n.* = .{ .cell = "n" };
    const one = try alloc.create(types.Expr);
    one.* = .{ .lit = .{ .int = 1 } };
    const d_from = try alloc.create(types.Expr);
    d_from.* = .{ .bin = .{ .op = .add, .l = n, .r = one } };

    const d = try alloc.create(types.Expr);
    d.* = .{ .cell = "d" };
    const two = try alloc.create(types.Expr);
    two.* = .{ .lit = .{ .int = 2 } };
    const e_from = try alloc.create(types.Expr);
    e_from.* = .{ .bin = .{ .op = .mul, .l = d, .r = two } };

    var cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 0 } },
        .{ .id = "d", .ty = .int, .from = d_from },
        .{ .id = "e", .ty = .int, .from = e_from },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();

    const order = try g.topoOrder();
    defer {
        for (order) |id| testing.allocator.free(id);
        testing.allocator.free(order);
    }

    // n must come before d, d before e.
    const ni = for (order, 0..) |id, i| {
        if (mem.eql(u8, id, "n")) break i;
    } else unreachable;
    const di = for (order, 0..) |id, i| {
        if (mem.eql(u8, id, "d")) break i;
    } else unreachable;
    const ei = for (order, 0..) |id, i| {
        if (mem.eql(u8, id, "e")) break i;
    } else unreachable;
    try testing.expect(ni < di);
    try testing.expect(di < ei);
}

test "property: self-cycle is detected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // d = d + 1  (reads itself)
    const self_ref = try alloc.create(types.Expr);
    self_ref.* = .{ .cell = "d" };
    const one = try alloc.create(types.Expr);
    one.* = .{ .lit = .{ .int = 1 } };
    const from = try alloc.create(types.Expr);
    from.* = .{ .bin = .{ .op = .add, .l = self_ref, .r = one } };
    var cells = [_]types.Cell{
        .{ .id = "d", .ty = .int, .from = from },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();

    try testing.expectError(error.Cycle, g.topoOrder());
    const cycle = try g.detectCycle();
    try testing.expect(cycle != null);
    defer {
        for (cycle.?) |id| testing.allocator.free(id);
        testing.allocator.free(cycle.?);
    }
    try testing.expectEqualStrings("d", cycle.?[0]);
}

test "property: indirect cycle reported through detectCycle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // a reads b, b reads a
    const a_from = try alloc.create(types.Expr);
    a_from.* = .{ .cell = "b" };
    const b_from = try alloc.create(types.Expr);
    b_from.* = .{ .cell = "a" };

    var cells = [_]types.Cell{
        .{ .id = "a", .ty = .int, .from = a_from },
        .{ .id = "b", .ty = .int, .from = b_from },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();

    const cycle = try g.detectCycle();
    try testing.expect(cycle != null);
    defer {
        for (cycle.?) |id| testing.allocator.free(id);
        testing.allocator.free(cycle.?);
    }
    // a cycle path of length 2: [a, b, a] or [b, a, b]
    try testing.expectEqual(@as(usize, 3), cycle.?.len);
    try testing.expectEqualStrings(cycle.?[0], cycle.?[2]);
}

test "property: filter predicate's cell ref is a dep" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // d = items |> filter "active" == flag
    const pred_to = try alloc.create(types.Expr);
    pred_to.* = .{ .cell = "flag" };
    const of = try alloc.create(types.Expr);
    of.* = .{ .cell = "items" };
    const from = try alloc.create(types.Expr);
    from.* = .{ .func = .{ .f = .{ .filter = .{ .field = "active", .to = pred_to } }, .of = of } };
    var items_ty = types.Ty{ .rec = &[_]types.Field{ .{ .name = "active", .ty = .bool } } };
    var out_ty = types.Ty{ .rec = &[_]types.Field{} };
    var cells = [_]types.Cell{
        .{ .id = "items", .ty = .{ .list = &items_ty } },
        .{ .id = "flag", .ty = .bool, .init = .{ .bool = true } },
        .{ .id = "d", .ty = .{ .list = &out_ty }, .from = from },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();

    const p = g.property("d").?;
    try testing.expect(p.is_derived);
    var found_items = false;
    var found_flag = false;
    for (p.deps) |dep| {
        if (mem.eql(u8, dep, "items")) found_items = true;
        if (mem.eql(u8, dep, "flag")) found_flag = true;
    }
    try testing.expect(found_items);
    try testing.expect(found_flag);
}

test "property: derivedCount counts only derived cells" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const from = try alloc.create(types.Expr);
    from.* = .{ .cell = "n" };
    var cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 0 } },
        .{ .id = "d", .ty = .int, .from = from },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();
    try testing.expectEqual(@as(usize, 1), g.derivedCount());
}

test "property: topo order over an acyclic graph matches detectCycle null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const from = try alloc.create(types.Expr);
    from.* = .{ .cell = "n" };
    var cells = [_]types.Cell{
        .{ .id = "n", .ty = .int, .init = .{ .int = 0 } },
        .{ .id = "d", .ty = .int, .from = from },
    };
    var app = testApp(testing.allocator, &cells);
    defer app.deinit();
    var g = try Graph.build(&app, testing.allocator);
    defer g.deinit();

    const order = try g.topoOrder();
    defer {
        for (order) |id| testing.allocator.free(id);
        testing.allocator.free(order);
    }
    try testing.expectEqual(@as(usize, 2), order.len);
    try testing.expect((try g.detectCycle()) == null);
}
