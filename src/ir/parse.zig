//! Pure IR core — wire contract: name/read parsers + fractional positioning.
//! Faithful port of the read*/name* methods and Ir.mid/spread in kernel/ir/Ir.hx.

const std = @import("std");
const types = @import("types.zig");

// --- Fractional positioning -------------------------------------------------

fn dv(s: []const u8, i: usize) i32 {
    const c = if (i < s.len) s[i] else 0;
    if (c >= '0' and c <= '9') return @as(i32, @intCast(c - '0'));
    if (c >= 'A' and c <= 'Z') return @as(i32, @intCast(c - 'A')) + 10;
    if (c >= 'a' and c <= 'z') return @as(i32, @intCast(c - 'a')) + 36;
    if (c == '$') return 62;
    if (c == '_') return 63;
    return 0;
}

/// Fractional midpoint: a < mid(a,b) < b at the wider of the two widths.
pub fn mid(a: []const u8, b: []const u8, alloc: std.mem.Allocator) ![]u8 {
    if (b.len == 0) {
        var out = try alloc.alloc(u8, a.len + 1);
        @memcpy(out[0..a.len], a);
        out[a.len] = types.POS[31]; // "5"
        return out;
    }
    if (a.len == 0) return halve(b, alloc);
    const n = @max(a.len, b.len);
    var sum = try alloc.alloc(i32, n);
    defer alloc.free(sum);
    var carry: i32 = 0;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const t = dv(a, i) + dv(b, i) + carry;
        sum[i] = @rem(t, 62);
        carry = @divTrunc(t, 62);
    }
    var out = try alloc.alloc(u8, n);
    var r = carry;
    var j: usize = 0;
    while (j < n) : (j += 1) {
        const t = r * 62 + sum[j];
        out[j] = types.POS[@as(u6, @intCast(t >> 1))];
        r = t & 1;
    }
    return out;
}

fn halve(b: []const u8, alloc: std.mem.Allocator) ![]u8 {
    var out = try alloc.alloc(u8, b.len);
    var r: i32 = 0;
    for (b, 0..) |_, i| {
        const t = r * 62 + dv(b, i);
        out[i] = types.POS[@as(u6, @intCast(t >> 1))];
        r = t & 1;
    }
    return out;
}

/// Evenly-spaced two-digit positions for a rebalanced parent's children.
pub fn spread(n: usize, alloc: std.mem.Allocator) ![]u8 {
    var out = try alloc.alloc(u8, n * 2);
    for (0..n) |i| {
        const v = @divTrunc(@as(i32, @intCast((i + 1))) * 3844, @as(i32, @intCast(n + 1)));
        out[i * 2] = types.POS[@as(u6, @intCast(@divTrunc(v, 62)))];
        out[i * 2 + 1] = types.POS[@as(u6, @intCast(@rem(v, 62)))];
    }
    return out;
}

// --- name/read parsers -----------------------------------------------------

pub fn dirName(d: types.Dir) []const u8 {
    return switch (d) {
        .h => "h",
        .v => "v",
    };
}

pub fn readDir(s: []const u8) ?types.Dir {
    if (std.mem.eql(u8, s, "h")) return .h;
    if (std.mem.eql(u8, s, "v")) return .v;
    return null;
}

pub fn rankName(r: types.SpaceRank) []const u8 {
    return switch (r) {
        .micro => "micro",
        .inline_rank => "inline",
        .within_group => "within-group",
        .group_pad => "group-pad",
        .between_groups => "between-groups",
        .between_sections => "between-sections",
        .page => "page",
    };
}

pub fn readRank(s: []const u8) ?types.SpaceRank {
    if (std.mem.eql(u8, s, "micro")) return .micro;
    if (std.mem.eql(u8, s, "inline")) return .inline_rank;
    if (std.mem.eql(u8, s, "within-group")) return .within_group;
    if (std.mem.eql(u8, s, "group-pad")) return .group_pad;
    if (std.mem.eql(u8, s, "between-groups")) return .between_groups;
    if (std.mem.eql(u8, s, "between-sections")) return .between_sections;
    if (std.mem.eql(u8, s, "page")) return .page;
    return null;
}

pub fn tyName(t: types.Ty) []const u8 {
    return switch (t) {
        .int => "int",
        .str => "str",
        .bool => "bool",
        .list => "list",
        .rec => "rec",
    };
}

pub fn readTy(s: []const u8) ?types.Ty {
    if (std.mem.eql(u8, s, "int")) return .int;
    if (std.mem.eql(u8, s, "str")) return .str;
    if (std.mem.eql(u8, s, "bool")) return .bool;
    return null;
}

pub fn fnName(f: types.Fn) []const u8 {
    return switch (f) {
        .id_str => "id-str",
        .upper => "upper",
        .show_int => "show-int",
        .show_bool => "show-bool",
        .read_int => "read-int",
        .count => "count",
        .project => "project",
        .sort => "sort",
        .filter => "filter",
    };
}

pub fn readFn(s: []const u8) ?types.Fn {
    if (std.mem.eql(u8, s, "id-str")) return .id_str;
    if (std.mem.eql(u8, s, "upper")) return .upper;
    if (std.mem.eql(u8, s, "show-int")) return .show_int;
    if (std.mem.eql(u8, s, "show-bool")) return .show_bool;
    if (std.mem.eql(u8, s, "read-int")) return .read_int;
    if (std.mem.eql(u8, s, "count")) return .count;
    return null;
}

pub fn binName(b: types.BinOp) []const u8 {
    return switch (b) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
    };
}

pub fn readBin(s: []const u8) ?types.BinOp {
    if (std.mem.eql(u8, s, "+")) return .add;
    if (std.mem.eql(u8, s, "-")) return .sub;
    if (std.mem.eql(u8, s, "*")) return .mul;
    if (std.mem.eql(u8, s, "/")) return .div;
    if (std.mem.eql(u8, s, "%")) return .mod;
    return null;
}

pub fn slotName(sl: types.Slot) []const u8 {
    return switch (sl) {
        .text => "text",
        .label => "label",
    };
}

pub fn readSlot(s: []const u8) ?types.Slot {
    if (std.mem.eql(u8, s, "text")) return .text;
    if (std.mem.eql(u8, s, "label")) return .label;
    return null;
}

pub fn roleName(r: types.Role) []const u8 {
    return switch (r) {
        .head => "head",
        .sub => "sub",
        .body => "body",
        .note => "note",
        .nav => "nav",
        .item => "item",
        .media => "media",
        .val => "val",
        .none => "none",
    };
}

pub fn readRole(s: []const u8) ?types.Role {
    if (std.mem.eql(u8, s, "head")) return .head;
    if (std.mem.eql(u8, s, "sub")) return .sub;
    if (std.mem.eql(u8, s, "body")) return .body;
    if (std.mem.eql(u8, s, "note")) return .note;
    if (std.mem.eql(u8, s, "nav")) return .nav;
    if (std.mem.eql(u8, s, "item")) return .item;
    if (std.mem.eql(u8, s, "media")) return .media;
    if (std.mem.eql(u8, s, "val")) return .val;
    if (std.mem.eql(u8, s, "none")) return .none;
    return null;
}

pub fn colsName(c: types.Cols) []const u8 {
    return switch (c) {
        .c2 => "2",
        .c3 => "3",
        .c4 => "4",
        .c6 => "6",
    };
}

pub fn colsCount(c: types.Cols) u32 {
    return switch (c) {
        .c2 => 2,
        .c3 => 3,
        .c4 => 4,
        .c6 => 6,
    };
}

pub fn readCols(s: []const u8) ?types.Cols {
    if (std.mem.eql(u8, s, "2")) return .c2;
    if (std.mem.eql(u8, s, "3")) return .c3;
    if (std.mem.eql(u8, s, "4")) return .c4;
    if (std.mem.eql(u8, s, "6")) return .c6;
    return null;
}

pub fn kindName(k: types.NodeKind) []const u8 {
    return switch (k) {
        .stack => "stack",
        .text => "text",
        .button => "button",
        .input => "input",
        .each => "each",
        .img => "img",
        .grid => "grid",
        .screen => "screen",
        .checkout => "checkout",
    };
}

pub fn stepName(s: types.Step) []const u8 {
    return switch (s) {
        .key => |k| k,
        .field => |f| f,
        .row => "this row",
    };
}

pub fn actName(a: types.ActionData) []const u8 {
    return switch (a) {
        .set => "set",
        .toggle => "toggle",
        .incr => "incr",
        .append => "append",
        .drop => "drop",
        .patch => "patch",
        .move => "move",
    };
}

/// scopeId: a per-row derived cell id (cellId__key).
pub fn scopeId(id: []const u8, key: []const u8, alloc: std.mem.Allocator) ![]u8 {
    var out = try alloc.alloc(u8, id.len + 2 + key.len);
    @memcpy(out[0..id.len], id);
    @memcpy(out[id.len.."id.len+2"], "__");
    @memcpy(out[id.len + 2 ..], key);
    return out;
}
