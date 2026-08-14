//! Pure IR core — types.
//! Faithful port of kernel/ir/Ir.hx. Zero platform dependencies.
//!
//! Memory model: an App owns an ArenaAllocator. Every nested allocation
//! (Expr nodes, list-of-*Ty, string dups, VRec maps, VList/ChildEntry arrays)
//! comes from that arena and lives as long as the App. There is no per-node
//! free — deinit the whole App. This mirrors the Haxe kernel's GC model and
//! its "deep copy at every boundary" discipline (cloneApp / withRoot).

const std = @import("std");
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Identifier namespaces (Haxe abstracts over String). Slices, arena-backed.
// ---------------------------------------------------------------------------

pub const NodeId = []const u8;
pub const CellId = []const u8;

// ---------------------------------------------------------------------------
// Closed enums. Member names collapse Haxe's two-letter prefixes; the wire
// spellings (read* below) are the canonical contract.
// ---------------------------------------------------------------------------

pub const Dir = enum { h, v };
pub const Cols = enum { c2, c3, c4, c6 };
pub const SpaceRank = enum {
    micro,
    inline_rank,
    within_group,
    group_pad,
    between_groups,
    between_sections,
    page,
};
pub const BinOp = enum { add, sub, mul, div, mod };
pub const Ord = enum { up, down };
pub const Slot = enum { text, label };
pub const Role = enum { head, sub, body, note, nav, item, media, val, none };
pub const Gate = enum { shape, graph }; // G1Shape, G2Graph

pub const Field = struct {
    name: []const u8,
    ty: Ty,
};

/// Recursive type. `list` carries a pointer to break the recursion (a Ty's
/// size must be finite); `rec` uses a slice for the same reason.
pub const Ty = union(enum) {
    int,
    str,
    bool,
    list: *Ty,
    rec: []const Field,
};

pub const Pred = struct {
    field: []const u8,
    to: *Expr,
};

pub const Fn = union(enum) {
    id_str,
    upper,
    show_int,
    show_bool,
    read_int,
    count,
    project: struct { field: []const u8 },
    sort: struct { field: []const u8, dir: Ord },
    filter: Pred,
};

/// Recursive expression. Sub-expressions are heap nodes (pointer breaks the
/// recursion). XLit/XCell/XField are leaves.
pub const Expr = union(enum) {
    lit: Val,
    cell: CellId,
    field: []const u8,
    bin: struct { op: BinOp, l: *Expr, r: *Expr },
    func: struct { f: Fn, of: *Expr },
};

pub const Step = union(enum) {
    key: []const u8,
    field: []const u8,
    row,
};

pub const Path = struct {
    root: CellId,
    steps: []Step,
};

pub const Source = union(enum) {
    cell: CellId,
    field: []const u8,
};

pub const AField = struct {
    name: []const u8,
    from: *Expr,
};

pub const ActionData = union(enum) {
    set: struct { cell: CellId, to: Val },
    toggle: Path,
    incr: CellId,
    append: struct { list: CellId, seq: CellId, fields: []AField },
    drop: struct { list: CellId, key: *Expr },
    patch: struct { path: Path, to: Val },
    move: struct { from: CellId, to: CellId, key: CellId, before: ?CellId },
};

/// Recursive value. `list.items` and `rec` (a hash map) break the recursion.
pub const Val = union(enum) {
    int: i64,
    str: []const u8,
    bool: bool,
    list: struct { of: Ty, items: []Val },
    rec: std.StringHashMap(Val),
};

pub const NodeKind = union(enum) {
    stack: struct { dir: Dir, gap: SpaceRank, kids: []ChildEntry },
    text: []const u8,
    button: struct { label: []const u8, act: ActionData },
    input: struct { cell: CellId, placeholder: []const u8 },
    each: struct { src: CellId, kids: []ChildEntry },
    img: struct { src: []const u8, alt: []const u8 },
    grid: struct { cols: Cols, gap: SpaceRank, kids: []ChildEntry },
    screen: struct { at: CellId, kids: []ChildEntry },
    checkout: struct { label: []const u8, list: CellId },
};

pub const ChildEntry = struct {
    id: NodeId,
    pos: []const u8,
    k: NodeKind,
    style: Style = .{},
    role: Role = .none,
    x: ?i32 = null,
    y: ?i32 = null,
    w: ?i32 = null,
    h: ?i32 = null,
};

pub const Node = struct {
    id: NodeId,
    k: NodeKind,
    style: Style = .{},
    role: Role = .none,
};

pub const Cell = struct {
    id: CellId,
    ty: Ty,
    init: ?Val = null,
    from: ?*Expr = null,
};

pub const EdgeData = struct {
    src: Source,
    f: Fn,
    dst: NodeId,
    slot: Slot,
};

pub const App = struct {
    v: i32 = 0, // schema version; exactly 0
    cells: []Cell = &.{},
    edges: []EdgeData = &.{},
    root: Node = .{ .id = "", .k = .{ .text = "" } },
    clock: ?CellId = null,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *App) void {
        self.arena.deinit();
    }
};

pub const Refusal = struct {
    gate: Gate,
    path: []const u8,
    msg: []const u8,
};

pub const Checked = union(enum) {
    ok: Ty,
    refusal: []const u8,
};

// ---------------------------------------------------------------------------
// Design-system types (kernel/scale/Scale.hx). Style sits on every node and
// child; the paint/step/radius enums are the closed vocabulary the gates read.
// ---------------------------------------------------------------------------

pub const ColorRole = enum {
    surface_desk,
    text_primary,
    grammar,
    grammar_soft,
    golem,
    golem_soft,
    alive,
    alive_soft,
    refusal,
    refusal_soft,
};
pub const InkTone = enum { ik30, ik50, ik70, ik100 };
pub const PaperTone = enum { pa0, pa10, pa20, pa30, pa40, pa50 };
pub const BlueTone = enum { bl10, bl20, bl40, bl60, bl70, bl80 };
pub const AmberTone = enum { am10, am20, am40, am60, am70 };
pub const GreenTone = enum { gr10, gr20, gr60, gr70 };
pub const RedTone = enum { rd10, rd40, rd60, rd70 };

pub const Paint = union(enum) {
    role: ColorRole,
    ink: InkTone,
    paper: PaperTone,
    blue: BlueTone,
    amber: AmberTone,
    green: GreenTone,
    red: RedTone,
};

pub const TypeStep = enum {
    ts_m2, ts_m1, ts0, ts1, ts2, ts3, ts4, ts5, ts6, ts7,
    mono_m2, mono_m1, mono0,
};
pub const Radius = enum { s, m, l, full };
pub const Motion = enum { fast, base, slow };
pub const Stroke = enum { hair, thin, thick };
pub const Elev = enum { soft, mid, deep, hard };
pub const Measure = enum { narrow, text, wide, full };
pub const Align = enum { start, center, end };
pub const Family = enum { sans, serif, mono };
pub const Weight = enum { light, book, med, bold, black };
pub const Track = enum { tight, flat, wide };

pub const Border = struct {
    w: Stroke,
    p: Paint,
};

pub const Style = struct {
    text_align: ?Align = null,
    bg: ?Paint = null,
    border: ?Border = null,
    family: ?Family = null,
    fg: ?Paint = null,
    measure: ?Measure = null,
    motion: ?Motion = null,
    pad: ?SpaceRank = null,
    radius: ?Radius = null,
    shadow: ?Elev = null,
    step: ?TypeStep = null,
    track: ?Track = null,
    weight: ?Weight = null,
};

// ---------------------------------------------------------------------------
// Constants (Ir.*).
// ---------------------------------------------------------------------------

pub const MAX_DEPTH = 4;
pub const MAX_EXPR = 8;
pub const INT_MAX: i64 = 2147483647;
pub const INT_MIN: i64 = -2147483647 - 1;

/// Fractional positioning charset (base-62, plus '$','_').
pub const POS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz$_";

pub const dirs = [_]Dir{ .h, .v };
pub const roles = [_]Role{ .head, .sub, .body, .note, .nav, .item, .media, .val, .none };
pub const cols = [_]Cols{ .c2, .c3, .c4, .c6 };
pub const ranks = [_]SpaceRank{ .micro, .inline_rank, .within_group, .group_pad, .between_groups, .between_sections, .page };
pub const scalar_tys = [_]Ty{ .int, .str, .bool };
pub const fns = [_]Fn{ .id_str, .upper, .show_int, .show_bool, .read_int, .count };
pub const bins = [_]BinOp{ .add, .sub, .mul, .div, .mod };
pub const slots = [_]Slot{ .text, .label };
