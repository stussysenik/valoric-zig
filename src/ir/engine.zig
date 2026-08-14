//! Pure IR core — the engine: eval / apply / bin / gates / path resolution.
//! Faithful port of Ir.check/apply/eval/bin/resolve/patchIn/bindRow and the
//! value predicates in kernel/ir/Ir.hx. Every function that builds a value
//! takes an allocator (the App arena); none allocates on its own.

const std = @import("std");
const mem = std.mem;
const types = @import("types.zig");
const parse = @import("parse.zig");

// --- Integer arithmetic ----------------------------------------------------

/// Std.parseInt differs across targets (0x prefixes, whitespace). Accepted:
/// one optional leading "-" then one or more ASCII digits, nothing else.
/// Every other string is 0. Capped past int range so the mantissa stays exact
/// on every target; clamp saturates from there.
pub fn readInt(s: []const u8) i64 {
    if (s.len == 0) return 0;
    var i: usize = 0;
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        i = 1;
        if (s.len == 1) return 0;
    }
    var n: f64 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < 48 or c > 57) return 0;
        if (n < 4294967296.0) n = n * 10.0 + @as(f64, @floatFromInt(c - 48));
    }
    return clamp(if (neg) -n else n);
}

pub fn clamp(n: f64) i64 {
    if (n >= @as(f64, @floatFromInt(types.INT_MAX))) return types.INT_MAX;
    if (n <= @as(f64, @floatFromInt(types.INT_MIN))) return types.INT_MIN;
    return @as(i64, @intFromFloat(n));
}

fn wide(i: i64) f64 {
    return @as(f64, @floatFromInt(i)) * 1.0;
}

/// Remainder of a quotient truncated toward zero, so the sign follows the left
/// operand instead of the host's % operator. Float end to end: INT_MIN/-1
/// overflows an Int quotient on the way to the remainder.
fn rem(a: f64, b: f64) f64 {
    const q = a / b;
    return a - b * if (q < 0) @ceil(q) else @floor(q);
}

// --- Type predicates -------------------------------------------------------

pub fn aTy(t: types.Ty) []const u8 {
    return switch (t) {
        .int => "an int",
        .str => "a str",
        .bool => "a bool",
        .list => "a list",
        .rec => "a record",
    };
}

fn scalar(t: types.Ty) bool {
    return switch (t) {
        .int, .str, .bool => true,
        .list, .rec => false,
    };
}

pub fn elemFields(t: types.Ty) ?[]const types.Field {
    return switch (t) {
        .list => |inner| switch (inner.*) {
            .rec => |fs| fs,
            else => null,
        },
        else => null,
    };
}

pub fn fieldTy(fs: []const types.Field, name: []const u8) ?types.Ty {
    for (fs) |f| if (mem.eql(u8, f.name, name)) return f.ty;
    return null;
}

pub fn fieldNames(fs: []types.Field, alloc: mem.Allocator) ![]u8 {
    const sorted = try alloc.dupe(types.Field, fs);
    defer alloc.free(sorted);
    const Ctx = struct {
        pub fn less(_: @This(), a: types.Field, b: types.Field) bool {
            return mem.order(u8, a.name, b.name) == .lt;
        }
    };
    std.sort.insertion(types.Field, sorted, Ctx{}, Ctx.less);
    var buf = std.ArrayList(u8).init(alloc);
    defer buf.deinit();
    for (sorted, 0..) |f, i| {
        if (i > 0) try buf.appendSlice(", ");
        try buf.appendSlice("\"");
        try buf.appendSlice(f.name);
        try buf.appendSlice("\"");
    }
    return buf.toOwnedSlice();
}

fn sortFields(fs: []const types.Field, alloc: mem.Allocator) ![]types.Field {
    const out = try alloc.dupe(types.Field, fs);
    const Ctx = struct {
        pub fn less(_: @This(), a: types.Field, b: types.Field) bool {
            return mem.order(u8, a.name, b.name) == .lt;
        }
    };
    std.sort.insertion(types.Field, out, Ctx{}, Ctx.less);
    return out;
}

// --- Structural type equality ---------------------------------------------

pub fn eqTy(a: types.Ty, b: types.Ty, alloc: mem.Allocator) bool {
    switch (a) {
        .int => if (b == .int) return true,
        .str => if (b == .str) return true,
        .bool => if (b == .bool) return true,
        .list => |xa| if (b == .list) return eqTy(xa.*, b.list.*, alloc),
        .rec => |fa| if (b == .rec) {
            const fb = b.rec;
            if (fa.len != fb.len) return false;
            const sa = sortFields(fa, alloc) catch unreachable;
            defer alloc.free(sa);
            const sb = sortFields(fb, alloc) catch unreachable;
            defer alloc.free(sb);
            for (sa, sb) |af, bf| {
                if (!mem.eql(u8, af.name, bf.name) or !eqTy(af.ty, bf.ty, alloc)) return false;
            }
            return true;
        },
    }
    return false;
}

// --- Values ----------------------------------------------------------------

/// The type of a value. A record value rebuilds its field types from each
/// stored value, sorted by name — the counterpart of Ir.tyOf.
pub fn tyOf(v: types.Val, alloc: mem.Allocator) !types.Ty {
    return switch (v) {
        .int => .int,
        .str => .str,
        .bool => .bool,
        .list => |of| .{ .list = of },
        .rec => |fields| {
            var fs = try alloc.alloc(types.Field, fields.count());
            var n: usize = 0;
            var it = fields.iterator();
            while (it.next()) |kv| {
                fs[n] = .{ .name = kv.key, .ty = try tyOf(kv.value, alloc) };
                n += 1;
            }
            const sorted = try sortFields(fs, alloc);
            alloc.free(fs);
            return types.Ty{ .rec = sorted };
        },
    };
}

pub fn zero(t: types.Ty, alloc: mem.Allocator) !types.Val {
    return switch (t) {
        .int => types.Val{ .int = 0 },
        .str => types.Val{ .str = "" },
        .bool => types.Val{ .bool = false },
        .list => |of| {
            const items = try alloc.alloc(types.Val, 0);
            return types.Val{ .list = .{ .of = of.*, .items = items } };
        },
        .rec => |fs| {
            var m = std.StringHashMap(types.Val).init(alloc);
            for (fs) |f| try m.put(f.name, try zero(f.ty, alloc));
            return types.Val{ .rec = m };
        },
    };
}

// --- Structural value equality --------------------------------------------

pub fn eqVal(a: ?types.Val, b: ?types.Val, alloc: mem.Allocator) bool {
    if (a == null or b == null) return a == null and b == null;
    return eqAt(a.?, b.?, 0, alloc);
}

fn eqAt(a: types.Val, b: types.Val, d: usize, alloc: mem.Allocator) bool {
    if (d + 1 > types.MAX_DEPTH) return false;
    switch (a) {
        .int => |xa| if (b == .int) return xa == b.int,
        .str => |xa| if (b == .str) return mem.eql(u8, xa, b.str),
        .bool => |xa| if (b == .bool) return xa == b.bool,
        .list => |xa| if (b == .list) {
            const xb = b.list;
            if (!eqTy(xa.of, xb.of, alloc) or xa.items.len != xb.items.len) return false;
            for (xa.items, xb.items) |ai, bi| {
                if (!eqAt(ai, bi, d + 1, alloc)) return false;
            }
            return true;
        },
        .rec => |fa| if (b == .rec) {
            const fb = b.rec;
            if (fa.count() != fb.count()) return false;
            var it = fa.iterator();
            while (it.next()) |kv| {
                const other = fb.get(kv.key);
                if (other == null or !eqAt(kv.value, other.?, d + 1, alloc)) return false;
            }
            return true;
        },
    }
    return false;
}

// --- Sorting (total order over values) -------------------------------------

fn valRank(v: ?types.Val) i32 {
    if (v == null) return 0;
    return switch (v.?) {
        .bool => 1,
        .int => 2,
        .str => 3,
        .list => 4,
        .rec => 5,
    };
}

fn cmpVal(a: ?types.Val, b: ?types.Val) i32 {
    const ra = valRank(a);
    const rb = valRank(b);
    if (ra != rb) return if (ra < rb) -1 else 1;
    if (a == null) return 0;
    switch (a.?) {
        .int => |xa| if (b.? == .int) {
            const xb = b.?.int;
            return if (xa < xb) -1 else if (xa > xb) 1 else 0;
        },
        .str => |xa| if (b.? == .str) {
            return switch (mem.order(u8, xa, b.?.str)) {
                .lt => -1,
                .gt => 1,
                .eq => 0,
            };
        },
        .bool => |xa| if (b.? == .bool) {
            const xb = b.?.bool;
            if (xa == xb) return 0;
            return if (xa) 1 else -1;
        },
        else => {},
    }
    return 0;
}

fn fieldOf(v: types.Val, name: []const u8) ?types.Val {
    return switch (v) {
        .rec => |f| f.get(name),
        else => null,
    };
}

fn keepItems(items: []types.Val, field: []const u8, to: types.Val, alloc: mem.Allocator) ![]types.Val {
    var out = std.ArrayList(types.Val).init(alloc);
    defer out.deinit();
    for (items) |it| {
        const got = fieldOf(it, field);
        if (got != null and eqVal(got, to, alloc)) try out.append(it);
    }
    return out.toOwnedSlice();
}

fn sortItems(items: []types.Val, field: []const u8, dir: types.Ord, alloc: mem.Allocator) ![]types.Val {
    const Seat = struct { i: usize, v: types.Val };
    var seats = try alloc.alloc(Seat, items.len);
    defer alloc.free(seats);
    for (items, 0..) |v, i| seats[i] = .{ .i = i, .v = v };
    const DirCtx = struct {
        d: types.Ord,
        field: []const u8,
        pub fn less(self: @This(), a: Seat, b: Seat) bool {
            const c = cmpVal(fieldOf(a.v, self.field), fieldOf(b.v, self.field));
            if (c == 0) return a.i < b.i;
            const s = if (self.d == .up) c else -c;
            return s < 0;
        }
    };
    std.sort.insertion(Seat, seats, DirCtx{ .d = dir, .field = field }, DirCtx.less);
    var out = try alloc.alloc(types.Val, items.len);
    for (seats, 0..) |s, i| out[i] = s.v;
    return out;
}

// --- λ typing (Ir.check) ---------------------------------------------------

fn wants(f: types.Fn, t: types.Ty, alloc: mem.Allocator) !types.Checked {
    return .{ .refusal = try std.fmt.allocPrint(alloc, "{s} wants {s} source", .{ parse.fnName(f), aTy(t) }) };
}

pub fn check(f: types.Fn, inn: types.Ty, alloc: mem.Allocator) !types.Checked {
    return switch (f) {
        .id_str, .upper => if (eqTy(inn, .str, alloc)) .{ .ok = .str } else wants(f, .str, alloc),
        .show_int => if (eqTy(inn, .int, alloc)) .{ .ok = .str } else wants(f, .int, alloc),
        .show_bool => if (eqTy(inn, .bool, alloc)) .{ .ok = .str } else wants(f, .bool, alloc),
        .read_int => if (eqTy(inn, .str, alloc)) .{ .ok = .int } else wants(f, .str, alloc),
        .count => if (inn == .list) .{ .ok = .int } else .{ .refusal = "count wants a list source" },
        .project => |p| {
            const fs = elemFields(inn);
            if (fs == null) return .{ .refusal = "project wants a list of records source" };
            const t = fieldTy(fs.?, p.field);
            if (t == null) return .{ .refusal = try std.fmt.allocPrint(alloc, "project \"{s}\" is absent", .{p.field}) };
            const tp = try alloc.create(types.Ty);
            tp.* = t.?;
            return .{ .ok = .{ .list = tp } };
        },
        .sort => |s| {
            const fs = elemFields(inn);
            if (fs == null) return .{ .refusal = "sort wants a list of records source" };
            const t = fieldTy(fs.?, s.field);
            if (t == null) return .{ .refusal = try std.fmt.allocPrint(alloc, "sort \"{s}\" is absent", .{s.field}) };
            if (!scalar(t.?)) return .{ .refusal = try std.fmt.allocPrint(alloc, "sort \"{s}\" is {s}, sort wants a scalar field", .{ s.field, aTy(t.?) }) };
            return .{ .ok = inn };
        },
        .filter => |pred| {
            const fs = elemFields(inn);
            if (fs == null) return .{ .refusal = "filter wants a list of records source" };
            const t = fieldTy(fs.?, pred.field);
            if (t == null) return .{ .refusal = try std.fmt.allocPrint(alloc, "filter \"{s}\" is absent", .{pred.field}) };
            switch (pred.to.*) {
                .cell, .field, .bin, .func => return .{ .ok = inn },
                .lit => |v| {
                    if (eqTy(try tyOfVal(v, alloc), t.?, alloc)) return .{ .ok = inn };
                    return .{ .refusal = try std.fmt.allocPrint(alloc, "filter \"{s}\" is {s}, the literal holds {s}", .{ pred.field, aTy(t.?), aTy(try tyOfVal(v, alloc)) }) };
                },
            }
        },
    };
}

/// tyOf for a literal value without allocation (literals in this runtime carry
/// no record whose field-type rebuild needs an arena). Used by check's
/// filter-literal path.
fn tyOfVal(v: types.Val, alloc: mem.Allocator) !types.Ty {
    return switch (v) {
        .int => .int,
        .str => .str,
        .bool => .bool,
        .list => |list| {
            const tp = try alloc.create(types.Ty);
            tp.* = list.of;
            return .{ .list = tp };
        },
        .rec => .{ .rec = &[_]types.Field{} },
    };
}

// --- λ application (Ir.apply) ----------------------------------------------

pub fn apply(f: types.Fn, v: types.Val, alloc: mem.Allocator) !types.Val {
    return switch (f) {
        .id_str => if (v == .str) v else error.IllTypedEdge,
        .upper => if (v == .str) .{ .str = try upper(v.str, alloc) } else error.IllTypedEdge,
        .show_int => if (v == .int) .{ .str = try std.fmt.allocPrint(alloc, "{d}", .{v.int}) } else error.IllTypedEdge,
        .show_bool => if (v == .bool) .{ .str = if (v.bool) "true" else "false" } else error.IllTypedEdge,
        .read_int => if (v == .str) .{ .int = readInt(v.str) } else error.IllTypedEdge,
        .count => if (v == .list) .{ .int = @as(i64, @intCast(v.list.items.len)) } else error.IllTypedEdge,
        .sort => |s| if (v == .list) {
            const sorted = try sortItems(v.list.items, s.field, s.dir, alloc);
            return types.Val{ .list = .{ .of = v.list.of, .items = sorted } };
        } else error.IllTypedEdge,
        .project => |p| if (v == .list) {
            const fs = switch (v.list.of) {
                .rec => |ff| ff,
                else => return error.IllTypedEdge,
            };
            const t = fieldTy(fs, p.field) orelse return error.IllTypedEdge;
            const items = v.list.items;
            var out = try alloc.alloc(types.Val, items.len);
            for (items, 0..) |it, i| {
                const got = fieldOf(it, p.field);
                out[i] = got orelse try zero(t, alloc);
            }
            const tp = try alloc.create(types.Ty);
            tp.* = t;
            return types.Val{ .list = .{ .of = tp.*, .items = out } };
        } else error.IllTypedEdge,
        .filter => error.FilterInApply,
    };
}

fn upper(s: []const u8, alloc: mem.Allocator) ![]u8 {
    var out = try alloc.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
    return out;
}

// --- Expression evaluation (Ir.eval) ---------------------------------------

/// The two lookups belong to whoever holds the cell table and knows the
/// enclosing row, so the derived pass and the press path share one evaluator.
/// A cell cannot compute one value in a slot and another in an action.
pub const EvalCtx = struct {
    cell_fn: *const fn (handle: *anyopaque, id: types.CellId) ?types.Val,
    field_fn: *const fn (handle: *anyopaque, name: []const u8) ?types.Val,
    handle: *anyopaque,
};

pub fn eval(x: *const types.Expr, ctx: EvalCtx, alloc: mem.Allocator) !types.Val {
    return switch (x.*) {
        .lit => |v| v,
        .cell => |c| {
            const v = ctx.cell_fn(ctx.handle, c);
            if (v == null) return error.UnknownCell;
            return v.?;
        },
        .field => |name| {
            const v = ctx.field_fn(ctx.handle, name);
            if (v == null) return error.UnknownField;
            return v.?;
        },
        .bin => |b| {
            const l = try eval(b.l, ctx, alloc);
            const r = try eval(b.r, ctx, alloc);
            return bin(b.op, l, r, alloc);
        },
        .func => |f| {
            const inner = try eval(f.of, ctx, alloc);
            if (f.f == .filter) {
                const pred = f.f.filter;
                if (inner != .list) return error.IllTypedFilter;
                const to = try eval(pred.to, ctx, alloc);
                const kept = try keepItems(inner.list.items, pred.field, to, alloc);
                return types.Val{ .list = .{ .of = inner.list.of, .items = kept } };
            }
            return apply(f.f, inner, alloc);
        },
    };
}

pub fn bin(op: types.BinOp, l: types.Val, r: types.Val, alloc: mem.Allocator) !types.Val {
    return switch (op) {
        .add => {
            if (l == .str and r == .str) return .{ .str = try concat(l.str, r.str, alloc) };
            if (l == .int and r == .int) return .{ .int = clamp(wide(l.int) + wide(r.int)) };
            return error.IllTypedBin;
        },
        .sub => if (l == .int and r == .int) .{ .int = clamp(wide(l.int) - wide(r.int)) } else error.IllTypedBin,
        .mul => if (l == .int and r == .int) .{ .int = clamp(wide(l.int) * wide(r.int)) } else error.IllTypedBin,
        .div => if (l == .int and r == .int) .{ .int = if (r.int == 0) 0 else clamp(@divTrunc(wide(l.int), wide(r.int))) } else error.IllTypedBin,
        .mod => if (l == .int and r == .int) .{ .int = if (r.int == 0) 0 else clamp(rem(wide(l.int), wide(r.int))) } else error.IllTypedBin,
    };
}

fn concat(a: []const u8, b: []const u8, alloc: mem.Allocator) ![]u8 {
    var out = try alloc.alloc(u8, a.len + b.len);
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

// --- Path resolution -------------------------------------------------------

pub fn resolve(v: types.Val, steps: []types.Step) ?types.Val {
    var cur: ?types.Val = v;
    for (steps) |s| {
        if (cur == null) return null;
        cur = step(cur.?, s);
    }
    return cur;
}

fn step(v: types.Val, s: types.Step) ?types.Val {
    switch (s) {
        .key => |k| {
            if (v != .list) return null;
            for (v.list.items) |it| {
                if (it == .rec) {
                    const kk = it.rec.get("key");
                    if (kk != null and kk.? == .str and mem.eql(u8, kk.?.str, k)) return it;
                }
            }
            return null;
        },
        .field => |name| {
            if (v != .rec) return null;
            return v.rec.get(name);
        },
        .row => return null,
    }
}

/// Rebuild a value with one place replaced, sharing nothing it changed and
/// copying nothing it did not. None when the path does not resolve.
pub fn patchIn(v: types.Val, steps: []types.Step, to: types.Val, alloc: mem.Allocator) !?types.Val {
    if (steps.len == 0) return to;
    const rest = steps[1..];
    switch (steps[0]) {
        .key => |k| {
            if (v != .list) return null;
            var out = try alloc.alloc(types.Val, v.list.items.len);
            var hit = false;
            for (v.list.items, 0..) |it, i| {
                const mine = !hit and it == .rec and blk: {
                    const kk = it.rec.get("key");
                    break :blk kk != null and kk.? == .str and mem.eql(u8, kk.?.str, k);
                };
                if (mine) {
                    const sub = try patchIn(it, rest, to, alloc);
                    if (sub == null) return null;
                    hit = true;
                    out[i] = sub.?;
                } else {
                    out[i] = it;
                }
            }
            if (!hit) return null;
            return types.Val{ .list = .{ .of = v.list.of, .items = out } };
        },
        .field => |name| {
            if (v != .rec) return null;
            if (!v.rec.contains(name)) return null;
            const sub = try patchIn(v.rec.get(name).?, rest, to, alloc);
            if (sub == null) return null;
            var m = std.StringHashMap(types.Val).init(alloc);
            var it = v.rec.iterator();
            while (it.next()) |kv| try m.put(kv.key_ptr.*, kv.value_ptr.*);
            try m.put(name, sub.?);
            return types.Val{ .rec = m };
        },
        .row => return null,
    }
}

/// Bind a path's PRow steps to a pressed row's key. An unbound row stays as a
/// PRow (it resolves to none). Returns a new steps slice in `alloc`.
pub fn bindRow(p: types.Path, row: ?[]const u8, alloc: mem.Allocator) !types.Path {
    if (row == null) return .{ .root = p.root, .steps = p.steps };
    var steps = try alloc.alloc(types.Step, p.steps.len);
    for (p.steps, 0..) |s, i| {
        steps[i] = switch (s) {
            .row => types.Step{ .key = row.? },
            else => s,
        };
    }
    return .{ .root = p.root, .steps = steps };
}

// --- Deep copy -------------------------------------------------------------

pub fn copyVal(v: types.Val, alloc: mem.Allocator) !types.Val {
    return switch (v) {
        .int, .str, .bool => v,
        .list => |of| {
            var items = try alloc.alloc(types.Val, of.items.len);
            for (of.items, 0..) |it, i| items[i] = try copyVal(it, alloc);
            return types.Val{ .list = .{ .of = of, .items = items } };
        },
        .rec => |fields| {
            var m = std.StringHashMap(types.Val).init(alloc);
            var it = fields.iterator();
            while (it.next()) |kv| try m.put(kv.key, try copyVal(kv.value, alloc));
            return types.Val{ .rec = m };
        },
    };
}

pub fn copyExpr(x: types.Expr, alloc: mem.Allocator) !types.Expr {
    return switch (x) {
        .lit => |v| .{ .lit = try copyVal(v, alloc) },
        .cell => x,
        .field => x,
        .bin => |b| {
            const l = try alloc.create(types.Expr);
            const r = try alloc.create(types.Expr);
            l.* = try copyExpr(b.l.*, alloc);
            r.* = try copyExpr(b.r.*, alloc);
            return types.Expr{ .bin = .{ .op = b.op, .l = l, .r = r } };
        },
        .func => |f| {
            const of = try alloc.create(types.Expr);
            of.* = try copyExpr(f.of.*, alloc);
            return types.Expr{ .func = .{ .f = f.f, .of = of } };
        },
    };
}

pub fn cloneApp(src: *const types.App, alloc: mem.Allocator) !types.App {
    var cells = try alloc.alloc(types.Cell, src.cells.len);
    for (src.cells, 0..) |c, i| {
        var init: ?types.Val = null;
        if (c.init) |v| init = try copyVal(v, alloc);
        var from: ?*types.Expr = null;
        if (c.from) |e| {
            const node = try alloc.create(types.Expr);
            node.* = try copyExpr(e.*, alloc);
            from = node;
        }
        cells[i] = .{ .id = try alloc.dupe(u8, c.id), .ty = c.ty, .init = init, .from = from };
    }
    const edges = try alloc.alloc(types.EdgeData, src.edges.len);
    @memcpy(edges, src.edges);
    const root = try copyNode(src.root, alloc);
    const clock = if (src.clock) |clk| try alloc.dupe(u8, clk) else null;
    return types.App{ .v = src.v, .cells = cells, .edges = edges, .root = root, .clock = clock };
}

fn copyNode(n: types.Node, alloc: mem.Allocator) !types.Node {
    return types.Node{
        .id = try alloc.dupe(u8, n.id),
        .k = try copyKind(n.k, alloc),
        .style = n.style,
        .role = n.role,
    };
}

fn copyKind(k: types.NodeKind, alloc: mem.Allocator) !types.NodeKind {
    return switch (k) {
        .stack => |s| {
            var kids = try alloc.alloc(types.ChildEntry, s.kids.len);
            for (s.kids, 0..) |kid, i| kids[i] = try copyEntry(kid, alloc);
            return types.NodeKind{ .stack = .{ .dir = s.dir, .gap = s.gap, .kids = kids } };
        },
        .text => |t| types.NodeKind{ .text = try alloc.dupe(u8, t) },
        .button => |b| types.NodeKind{ .button = .{ .label = try alloc.dupe(u8, b.label), .act = b.act } },
        .input => |inp| types.NodeKind{ .input = .{ .cell = try alloc.dupe(u8, inp.cell), .placeholder = try alloc.dupe(u8, inp.placeholder) } },
        .each => |ea| {
            var kids = try alloc.alloc(types.ChildEntry, ea.kids.len);
            for (ea.kids, 0..) |kid, i| kids[i] = try copyEntry(kid, alloc);
            return types.NodeKind{ .each = .{ .src = try alloc.dupe(u8, ea.src), .kids = kids } };
        },
        .img => |im| types.NodeKind{ .img = .{ .src = try alloc.dupe(u8, im.src), .alt = try alloc.dupe(u8, im.alt) } },
        .grid => |g| {
            var kids = try alloc.alloc(types.ChildEntry, g.kids.len);
            for (g.kids, 0..) |kid, i| kids[i] = try copyEntry(kid, alloc);
            return types.NodeKind{ .grid = .{ .cols = g.cols, .gap = g.gap, .kids = kids } };
        },
        .screen => |sc| {
            var kids = try alloc.alloc(types.ChildEntry, sc.kids.len);
            for (sc.kids, 0..) |kid, i| kids[i] = try copyEntry(kid, alloc);
            return types.NodeKind{ .screen = .{ .at = try alloc.dupe(u8, sc.at), .kids = kids } };
        },
        .checkout => |co| types.NodeKind{ .checkout = .{ .label = try alloc.dupe(u8, co.label), .list = try alloc.dupe(u8, co.list) } },
    };
}

fn copyEntry(e: types.ChildEntry, alloc: mem.Allocator) !types.ChildEntry {
    return types.ChildEntry{
        .id = try alloc.dupe(u8, e.id),
        .pos = try alloc.dupe(u8, e.pos),
        .k = try copyKind(e.k, alloc),
        .style = e.style,
        .role = e.role,
        .x = e.x,
        .y = e.y,
        .w = e.w,
        .h = e.h,
    };
}

// --- Reads -----------------------------------------------------------------

pub fn ownsSlot(k: types.NodeKind, s: types.Slot) bool {
    return switch (k) {
        .text => s == .text,
        .button => s == .label,
        else => false,
    };
}

/// The first string a document says, in document order (kids sorted by pos).
pub fn firstText(k: types.NodeKind, alloc: mem.Allocator) mem.Allocator.Error!?[]const u8 {
    return switch (k) {
        .text => |t| if (t.len == 0) null else t,
        .stack => |s| try firstTextKids(s.kids, alloc),
        .each => |ea| try firstTextKids(ea.kids, alloc),
        .grid => |g| try firstTextKids(g.kids, alloc),
        .screen => |sc| try firstTextKids(sc.kids, alloc),
        else => null,
    };
}

fn firstTextKids(kids: []types.ChildEntry, alloc: mem.Allocator) !?[]const u8 {
    if (kids.len == 0) return null;
    var idx = try alloc.alloc(usize, kids.len);
    defer alloc.free(idx);
    for (0..kids.len) |i| idx[i] = i;
    // Selection sort by pos (fractional string compare) — small N.
    for (0..kids.len) |i| {
        var min = i;
        for (i + 1..kids.len) |j| {
            if (mem.order(u8, kids[idx[j]].pos, kids[idx[min]].pos) == .lt) min = j;
        }
        const tmp = idx[i];
        idx[i] = idx[min];
        idx[min] = tmp;
    }
    for (idx) |ii| {
        const t = try firstText(kids[ii].k, alloc);
        if (t != null and t.?.len > 0) return t;
    }
    return null;
}

pub fn nodeIds(app: *const types.App, alloc: mem.Allocator) ![]types.NodeId {
    var out = std.ArrayList(types.NodeId).init(alloc);
    defer out.deinit();
    try walkIds(&out, app.root.k);
    return out.toOwnedSlice();
}

fn walkIds(out: *std.ArrayList(types.NodeId), k: types.NodeKind) !void {
    switch (k) {
        .stack => |s| try walkKidIds(out, s.kids),
        .each => |ea| try walkKidIds(out, ea.kids),
        .grid => |g| try walkKidIds(out, g.kids),
        .screen => |sc| try walkKidIds(out, sc.kids),
        else => {},
    }
}

fn walkKidIds(out: *std.ArrayList(types.NodeId), kids: []types.ChildEntry) !void {
    for (kids) |c| {
        try out.append(c.id);
        try walkIds(out, c.k);
    }
}
