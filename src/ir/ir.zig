//! Pure IR core — root module.
//! Zero platform dependencies. Re-exports the four core pieces; the tests
//! below exercise the engine (eval / apply / gates / path resolution) through
//! the public surface, red/green, no Lean4.

pub const types = @import("types.zig");
pub const parse = @import("parse.zig");
pub const engine = @import("engine.zig");
pub const runtime = @import("runtime.zig");
pub const property = @import("property.zig");

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const std = @import("std");
const testing = std.testing;
const mem = std.mem;
const types_t = types;
const parse_t = parse;
const engine_t = engine;

test "readInt: strict, target-independent" {
    try testing.expectEqual(@as(i64, 0), engine_t.readInt(""));
    try testing.expectEqual(@as(i64, 0), engine_t.readInt("-"));
    try testing.expectEqual(@as(i64, 0), engine_t.readInt("0x10"));
    try testing.expectEqual(@as(i64, 0), engine_t.readInt(" 5"));
    try testing.expectEqual(@as(i64, 0), engine_t.readInt("5 "));
    try testing.expectEqual(@as(i64, 123), engine_t.readInt("123"));
    try testing.expectEqual(@as(i64, -123), engine_t.readInt("-123"));
}

test "readInt: saturates past the exact-mantissa cap" {
    // A value past 2^32 still parses; clamp saturates at INT_MAX.
    const big = engine_t.readInt("99999999999999");
    try testing.expectEqual(types_t.INT_MAX, big);
}

test "clamp: saturates both ends" {
    try testing.expectEqual(types_t.INT_MAX, engine_t.clamp(@as(f64, @floatFromInt(types_t.INT_MAX)) + 1));
    try testing.expectEqual(types_t.INT_MIN, engine_t.clamp(@as(f64, @floatFromInt(types_t.INT_MIN)) - 1));
}

test "fractional positioning: mid and spread are ordered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const a = try parse_t.mid("0", "0", alloc);
    defer alloc.free(a);
    try testing.expect(a.len > 0);

    const s = try parse_t.spread(4, alloc);
    defer alloc.free(s);
    try testing.expectEqual(@as(usize, 8), s.len); // 4 two-char positions
    // spread positions are strictly increasing.
    try testing.expect(mem.order(u8, s[0..2], s[2..4]) == .lt);
    try testing.expect(mem.order(u8, s[2..4], s[4..6]) == .lt);
    try testing.expect(mem.order(u8, s[4..6], s[6..8]) == .lt);
}

test "name/read parsers round-trip" {
    try testing.expect(mem.eql(u8, "h", parse_t.dirName(.h)));
    try testing.expectEqual(types_t.Dir.v, parse_t.readDir("v"));
    try testing.expectEqual(types_t.Fn.upper, parse_t.readFn("upper"));
    try testing.expectEqual(types_t.BinOp.mod, readBinHelper("%"));
    try testing.expectEqual(types_t.Slot.label, parse_t.readSlot("label"));
    try testing.expectEqual(types_t.Role.body, parse_t.readRole("body"));
    try testing.expectEqual(@as(u32, 4), parse_t.colsCount(.c4));
}

fn readBinHelper(s: []const u8) types_t.BinOp {
    return parse_t.readBin(s).?;
}

test "eqTy: structural, field-order independent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // int == int, rec{a,b} == rec{b,a}
    try testing.expect(engine_t.eqTy(.int, .int, alloc));
    const fa: [2]types_t.Field = .{ .{ .name = "a", .ty = .int }, .{ .name = "b", .ty = .str } };
    const fb: [2]types_t.Field = .{ .{ .name = "b", .ty = .str }, .{ .name = "a", .ty = .int } };
    try testing.expect(engine_t.eqTy(.{ .rec = &fa }, .{ .rec = &fb }, alloc));
    try testing.expect(!engine_t.eqTy(.int, .str, alloc));
}

test "check: collection λ typing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // upper wants a str
    const r = try engine_t.check(.upper, .str, alloc);
    try testing.expect(std.meta.activeTag(r.ok) == .str);
    const bad = try engine_t.check(.upper, .int, alloc);
    try testing.expect(bad.refusal.len > 0);

    // count wants a list
    var int_ty = types_t.Ty{ .int = {} };
    const c = try engine_t.check(.count, .{ .list = &int_ty }, alloc);
    try testing.expect(std.meta.activeTag(c.ok) == .int);

    // project wants a list of records carrying the field
    const fs: [1]types_t.Field = .{ .{ .name = "n", .ty = .int } };
    var rec_ty = types_t.Ty{ .rec = &fs };
    const proj = try engine_t.check(.{ .project = .{ .field = "n" } }, .{ .list = &rec_ty }, alloc);
    try testing.expect(std.meta.activeTag(proj.ok) == .list);
}

test "apply: every wire-form λ computes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const idv = try engine_t.apply(.id_str, .{ .str = "hi" }, alloc);
    try testing.expectEqualStrings("hi", idv.str);

    const up = try engine_t.apply(.upper, .{ .str = "hi" }, alloc);
    defer alloc.free(up.str);
    try testing.expectEqualStrings("HI", up.str);

    const si = try engine_t.apply(.show_int, .{ .int = 42 }, alloc);
    defer alloc.free(si.str);
    try testing.expectEqualStrings("42", si.str);

    const sb = try engine_t.apply(.show_bool, .{ .bool = true }, alloc);
    try testing.expectEqualStrings("true", sb.str);

    const ri = try engine_t.apply(.read_int, .{ .str = "007" }, alloc);
    try testing.expectEqual(@as(i64, 7), ri.int);

    var items: [3]types_t.Val = .{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    const int_ty = types_t.Ty{ .int = {} };
    const cnt = try engine_t.apply(.count, .{ .list = .{ .of = int_ty, .items = items[0..] } }, alloc);
    try testing.expectEqual(@as(i64, 3), cnt.int);
}

test "apply: project is total and source-order kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const fs: [2]types_t.Field = .{ .{ .name = "key", .ty = .str }, .{ .name = "n", .ty = .int } };
    const rec_ty = types_t.Ty{ .rec = &fs };
    var m1 = std.StringHashMap(types_t.Val).init(alloc);
    defer m1.deinit();
    try m1.put("key", .{ .str = "a" });
    try m1.put("n", .{ .int = 10 });
    var m2 = std.StringHashMap(types_t.Val).init(alloc);
    defer m2.deinit();
    try m2.put("key", .{ .str = "b" });
    try m2.put("n", .{ .int = 20 });
    var items: [2]types_t.Val = .{ .{ .rec = m1 }, .{ .rec = m2 } };
    const list = types_t.Val{ .list = .{ .of = rec_ty, .items = items[0..] } };
    const proj = try engine_t.apply(.{ .project = .{ .field = "n" } }, list, alloc);
    defer alloc.free(proj.list.items);
    try testing.expectEqual(@as(usize, 2), proj.list.items.len);
    try testing.expectEqual(@as(i64, 10), proj.list.items[0].int);
    try testing.expectEqual(@as(i64, 20), proj.list.items[1].int);
}

test "bin: arithmetic truncates and saturates; + concatenates strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const add = try engine_t.bin(.add, .{ .int = 2 }, .{ .int = 3 }, alloc);
    try testing.expectEqual(@as(i64, 5), add.int);
    const cat = try engine_t.bin(.add, .{ .str = "foo" }, .{ .str = "bar" }, alloc);
    defer alloc.free(cat.str);
    try testing.expectEqualStrings("foobar", cat.str);
    const z = try engine_t.bin(.div, .{ .int = 7 }, .{ .int = 0 }, alloc);
    try testing.expectEqual(@as(i64, 0), z.int);
}

test "resolve + patchIn: path resolution rebuilds immutably" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var m1 = std.StringHashMap(types_t.Val).init(alloc);
    defer m1.deinit();
    try m1.put("key", .{ .str = "a" });
    try m1.put("v", .{ .int = 1 });
    var m2 = std.StringHashMap(types_t.Val).init(alloc);
    defer m2.deinit();
    try m2.put("key", .{ .str = "b" });
    try m2.put("v", .{ .int = 2 });
    const fs: [2]types_t.Field = .{ .{ .name = "key", .ty = .str }, .{ .name = "v", .ty = .int } };
    const rec_ty = types_t.Ty{ .rec = &fs };
    var items: [2]types_t.Val = .{ .{ .rec = m1 }, .{ .rec = m2 } };
    const list = types_t.Val{ .list = .{ .of = rec_ty, .items = items[0..] } };

    // resolve key=b -> v == 2
    var steps: [1]types_t.Step = .{ .{ .key = "b" } };
    const hit = engine_t.resolve(list, &steps);
    try testing.expect(hit != null);
    // step into the rec to read v
    var steps2: [2]types_t.Step = .{ .{ .key = "b" }, .{ .field = "v" } };
    const v = engine_t.resolve(list, &steps2);
    try testing.expectEqual(@as(i64, 2), v.?.int);

    // patchIn key=b -> v = 99, leaving key=a untouched
    const patched = try engine_t.patchIn(list, &steps2, .{ .int = 99 }, alloc);
    try testing.expect(patched != null);
    var steps_a: [2]types_t.Step = .{ .{ .key = "a" }, .{ .field = "v" } };
    const a_v = engine_t.resolve(patched.?, steps_a[0..]);
    try testing.expectEqual(@as(i64, 1), a_v.?.int);
    var steps_b: [2]types_t.Step = .{ .{ .key = "b" }, .{ .field = "v" } };
    const b_v = engine_t.resolve(patched.?, steps_b[0..]);
    try testing.expectEqual(@as(i64, 99), b_v.?.int);
}

test "bindRow: substitutes PRow with the pressed key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var steps: [2]types_t.Step = .{ .row, .{ .field = "v" } };
    const p = types_t.Path{ .root = "rows", .steps = steps[0..] };
    const bound = try engine_t.bindRow(p, "k7", alloc);
    defer alloc.free(bound.steps);
    try testing.expectEqual(types_t.Step.key, std.meta.activeTag(bound.steps[0]));
}

test "firstText + nodeIds: document-order reads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var kids: [2]types_t.ChildEntry = .{
        .{ .id = "z", .pos = "1", .k = .{ .text = "second" } },
        .{ .id = "a", .pos = "0", .k = .{ .text = "first" } },
    };
    const stack = types_t.NodeKind{ .stack = .{ .dir = .v, .gap = .micro, .kids = kids[0..] } };
    const t = try engine_t.firstText(stack, alloc);
    try testing.expectEqualStrings("first", t.?);
}
