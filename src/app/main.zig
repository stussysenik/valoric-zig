//! Valoric canvas — the GUI shell.
//! Renders an IR App through raylib: lays out the node tree (stack/grid/each),
//! draws text/button/input, and routes clicks and keystrokes back into the IR
//! runtime as actions. The visual surface is the product — this is where the
//! pure IR becomes something a person can operate.

const std = @import("std");
const ir = @import("ir");
const core = @import("core");
const types = ir.types;
const runtime = ir.runtime;
const demo = @import("demo.zig");

const rl = @cImport(@cInclude("raylib.h"));

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

const INSET: f32 = 16; // screen margin
const GAP: f32 = 8; // default gap between children
const ROW_H: f32 = 34; // default row height
const TITLE_H: f32 = 40;

/// Assign a rect to every node. Two passes: measure (bottom-up) then allocate
/// (top-down). We store rects keyed by node id in a flat map for hit-testing.
const Layout = struct {
    rects: std.StringHashMap(Rect),
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) Layout {
        return .{ .rects = std.StringHashMap(Rect).init(alloc), .alloc = alloc };
    }

    fn deinit(self: *Layout) void {
        self.rects.deinit();
    }

    fn layoutRoot(self: *Layout, k: types.NodeKind, rect: Rect) !void {
        try self.walk(k, rect);
    }

    fn walk(self: *Layout, k: types.NodeKind, rect: Rect) std.mem.Allocator.Error!void {
        switch (k) {
            .stack => |s| try self.layoutStack(s, rect),
            .grid => |g| try self.layoutGrid(g, rect),
            .each => |ea| try self.layoutStack(.{ .dir = .v, .gap = ea.kids, .kids = ea.kids }, rect),
            .screen => |sc| try self.layoutStack(.{ .dir = .v, .gap = sc.kids, .kids = sc.kids }, rect),
            else => {},
        }
    }

    fn layoutStack(self: *Layout, s: anytype, rect: Rect) !void {
        const kids = s.kids;
        if (kids.len == 0) return;
        const n = @as(f32, @floatFromInt(kids.len));
        const is_h = s.dir == .h;

        if (is_h) {
            // Horizontal: equal-width columns, full height.
            const slot_w = (rect.w - GAP * (n - 1)) / n;
            var x = rect.x;
            for (kids) |c| {
                const r = Rect{ .x = x, .y = rect.y, .w = slot_w, .h = rect.h };
                try self.rects.put(c.id, r);
                try self.walk(c.k, r);
                x += slot_w + GAP;
            }
        } else {
            // Vertical: each child its own height (title vs row), stacked.
            var y = rect.y;
            for (kids) |c| {
                const h = if (c.role == .head) TITLE_H else ROW_H;
                const r = Rect{ .x = rect.x, .y = y, .w = rect.w, .h = h };
                try self.rects.put(c.id, r);
                try self.walk(c.k, r);
                y += h + GAP;
            }
        }
    }

    fn layoutGrid(self: *Layout, g: anytype, rect: Rect) !void {
        const kids = g.kids;
        if (kids.len == 0) return;
        const cols = @as(u32, switch (g.cols) {
            .c2 => 2, .c3 => 3, .c4 => 4, .c6 => 6,
        });
        const rows = (@as(f32, @floatFromInt(kids.len)) / @as(f32, @floatFromInt(cols)));
        const row_h = (rect.h - GAP * (rows - 1)) / rows;
        const col_w = (rect.w - GAP * (@as(f32, @floatFromInt(cols)) - 1)) / @as(f32, @floatFromInt(cols));
        for (kids, 0..) |c, i| {
            const col = @as(u32, @intCast(i)) % cols;
            const row = @as(u32, @intCast(i)) / cols;
            const r = Rect{
                .x = rect.x + @as(f32, @floatFromInt(col)) * (col_w + GAP),
                .y = rect.y + @as(f32, @floatFromInt(row)) * (row_h + GAP),
                .w = col_w,
                .h = row_h,
            };
            try self.rects.put(c.id, r);
            try self.walk(c.k, r);
        }
    }
};

// ---------------------------------------------------------------------------
// Renderer
// ---------------------------------------------------------------------------

const Color = rl.Color;

fn lerpColor(a: Color, b: Color, t: f32) Color {
    return Color{
        .r = @intFromFloat(@as(f32, @intCast(a.r)) + (@as(f32, @intCast(b.r)) - @as(f32, @intCast(a.r))) * t),
        .g = @intFromFloat(@as(f32, @intCast(a.g)) + (@as(f32, @intCast(b.g)) - @as(f32, @intCast(a.g))) * t),
        .b = @intFromFloat(@as(f32, @intCast(a.b)) + (@as(f32, @intCast(b.b)) - @as(f32, @intCast(a.b))) * t),
        .a = 255,
    };
}

const INK = Color{ .r = 235, .g = 238, .b = 245, .a = 255 }; // paper
const INK_SOFT = Color{ .r = 150, .g = 158, .b = 170, .a = 255 };
const SURFACE = Color{ .r = 20, .g = 22, .b = 27, .a = 255 }; // desk
const ACCENT = Color{ .r = 90, .g = 160, .b = 250, .a = 255 };
const ACCENT_DARK = Color{ .r = 60, .g = 120, .b = 210, .a = 255 };

const State = struct {
    rt: runtime.Runtime,
    app: types.App,
    layout: Layout,
    focused_input: ?types.CellId,
    input_buf: std.ArrayList(u8),
    dirty: bool,

    pub fn init(app: types.App, alloc: std.mem.Allocator) State {
        return .{
            .rt = runtime.Runtime.init(&app, alloc),
            .app = app,
            .layout = Layout.init(alloc),
            .focused_input = null,
            .input_buf = std.ArrayList(u8).empty,
            .dirty = true,
        };
    }

    pub fn deinit(self: *State) void {
        self.rt.deinit();
        self.app.deinit();
        self.layout.deinit();
        self.input_buf.deinit(self.layout.alloc);
    }

    fn relayout(self: *State) !void {
        self.layout.deinit();
        self.layout = Layout.init(self.rt.values.allocator);
        const full = Rect{ .x = INSET, .y = INSET, .w = 720 - INSET * 2, .h = 560 - INSET * 2 };
        try self.layout.layoutRoot(self.app.root.k, full);
    }

    fn markDirty(self: *State) void {
        self.dirty = true;
    }
};

fn drawText(text: []const u8, x: f32, y: f32, h: f32, color: Color) void {
    rl.DrawText(@ptrCast(text), @intFromFloat(x), @intFromFloat(y), @intFromFloat(h), color);
}

fn measureText(text: []const u8, h: f32) f32 {
    return @floatFromInt(rl.MeasureText(@ptrCast(text), @intFromFloat(h)));
}

fn drawButton(rect: Rect, label: []const u8, hot: bool) void {
    const bg = if (hot) ACCENT else ACCENT_DARK;
    rl.DrawRectangleRounded(Rectangle(rect), 0.4, 6, bg);
    const th = rect.h * 0.6;
    const tw = measureText(label, th);
    drawText(label, rect.x + (rect.w - tw) / 2, rect.y + (rect.h - th) / 2, th, INK);
}

fn drawRect(rect: Rect, bg: Color) void {
    rl.DrawRectangleRounded(Rectangle(rect), 0.3, 6, bg);
}

fn Rectangle(r: Rect) rl.Rectangle {
    return rl.Rectangle{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
}

/// Render one node into its layout rect. `st` supplies runtime values; `rt`
/// is the runtime (already set to the current row for `each` children).
fn renderNode(st: *State, id: types.NodeId, k: types.NodeKind) std.mem.Allocator.Error!void {
    const rect = st.layout.rects.get(id) orelse return;
    switch (k) {
        .text => |t| {
            var display = t;
            if (st.rt.resolveSlot(id, .text) catch null) |v| {
                if (v == .str) display = v.str;
            }
            const h = if (rect.h >= TITLE_H) rect.h * 0.7 else rect.h * 0.65;
            drawText(display, rect.x, rect.y + (rect.h - h) / 2, h, INK);
        },
        .button => |b| {
            const mouse = rl.GetMousePosition();
            const hot = mouse.x >= rect.x and mouse.x <= rect.x + rect.w and
                mouse.y >= rect.y and mouse.y <= rect.y + rect.h;
            drawButton(rect, b.label, hot);
        },
        .input => |inp| {
            const active = if (st.focused_input) |f| std.mem.eql(u8, f, inp.cell) else false;
            drawRect(rect, if (active) ACCENT else INK_SOFT);
            var shown = inp.placeholder;
            if (active and st.input_buf.items.len > 0) {
                shown = st.input_buf.items;
            } else {
                const cur = st.rt.cellValue(inp.cell) catch null;
                if (cur) |v| {
                    if (v == .str and v.str.len > 0) shown = v.str;
                }
            }
            const th = rect.h * 0.55;
            const cursor = if (active and (@rem(@as(i32, @intFromFloat(rl.GetTime())), 2) == 0)) "|" else "";
            var buf: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "{s}{s}", .{ shown, cursor }) catch "<->";
            drawText(line, rect.x + 8, rect.y + (rect.h - th) / 2, th, INK);
        },
        else => {},
    }
}

/// Walk the tree, rendering each node. Sets the row context for `each`.
fn renderTree(st: *State, k: types.NodeKind) std.mem.Allocator.Error!void {
    switch (k) {
        .stack => |s| try renderKids(st, s.kids),
        .grid => |g| try renderKids(st, g.kids),
        .each => |ea| {
            const list = (st.rt.cellValue(ea.src) catch return) orelse return;
            if (list != .list) return;
            for (list.list.items) |item| {
                st.rt.setRow(item);
                try renderKids(st, ea.kids);
            }
            st.rt.setRow(null);
        },
        .screen => |sc| try renderKids(st, sc.kids),
        .text, .button, .input, .img, .checkout => {
            // leaf rendered by caller with its id
        },
    }
}

fn renderKids(st: *State, kids: []const types.ChildEntry) std.mem.Allocator.Error!void {
    for (kids) |c| {
        try renderNode(st, c.id, c.k);
        try renderTree(st, c.k);
    }
}

/// Hit-test a click and run the action of whatever button/input was pressed.
fn handleClick(st: *State, x: f32, y: f32) !void {
    try walkKids(st, rootKids(st.app.root.k), x, y, null);
}

fn rootKids(k: types.NodeKind) []const types.ChildEntry {
    return switch (k) {
        .screen => |sc| sc.kids,
        .stack => |s| s.kids,
        .grid => |g| g.kids,
        .each => |ea| ea.kids,
        else => &[_]types.ChildEntry{},
    };
}

fn walkKids(st: *State, kids: []const types.ChildEntry, x: f32, y: f32, row: ?types.Val) !void {
    for (kids) |c| {
        const rect = st.layout.rects.get(c.id);
        const inside = rect != null and x >= rect.?.x and x <= rect.?.x + rect.?.w and y >= rect.?.y and y <= rect.?.y + rect.?.h;
        switch (c.k) {
            .button => |b| {
                if (inside) {
                    st.rt.setRow(row);
                    try st.rt.apply(b.act);
                    st.rt.setRow(null);
                    st.markDirty();
                    return;
                }
            },
            .input => |inp| {
                if (inside) {
                    st.focused_input = inp.cell;
                    st.input_buf.clearRetainingCapacity();
                    const cur = try st.rt.cellValue(inp.cell);
                    if (cur) |v| {
                        if (v == .str) {
                            if (v.str.len > 0) try st.input_buf.appendSlice(st.layout.alloc, v.str);
                        }
                    }
                    return;
                }
            },
            else => {},
        }
        // Recurse into containers (stack/grid/each/screen) to find nested hits.
        switch (c.k) {
            .stack, .grid, .screen => try walkKids(st, rootKids(c.k), x, y, row),
            .each => |ea| {
                const list = (st.rt.cellValue(ea.src) catch return) orelse return;
                if (list != .list) return;
                for (list.list.items) |item| {
                    try walkKids(st, ea.kids, x, y, item);
                }
            },
            else => {},
        }
    }
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const app = try demo.build(alloc);
    var st = State.init(app, alloc);
    defer {
        // app ownership moved into st; st.deinit frees it.
        st.deinit();
        _ = core;
    }

    rl.InitWindow(720, 560, "Valoric — IR Canvas");
    rl.SetTargetFPS(60);

    try st.relayout();

    while (!rl.WindowShouldClose()) {
        // --- Input -----------------------------------------------------
        if (rl.IsMouseButtonPressed(rl.MOUSE_LEFT_BUTTON)) {
            const m = rl.GetMousePosition();
            try handleClick(&st, m.x, m.y);
        }

        if (st.focused_input) |cell| {
            var needs_update = false;
            while (true) {
                const key = rl.GetCharPressed();
                if (key == 0) break;
                if (key == 8) {
                    if (st.input_buf.items.len > 0) {
                        _ = st.input_buf.pop();
                        needs_update = true;
                    }
                } else if (key >= 32 and st.input_buf.items.len < 200) {
                    try st.input_buf.append(st.layout.alloc, @as(u8, @intCast(key)));
                    needs_update = true;
                }
            }
            if (rl.IsKeyPressed(rl.KEY_ENTER)) {
                try st.rt.values.put(cell, .{ .str = try alloc.dupe(u8, st.input_buf.items) });
                st.focused_input = null;
                st.markDirty();
            } else if (needs_update) {
                try st.rt.values.put(cell, .{ .str = try alloc.dupe(u8, st.input_buf.items) });
            }
        }

        if (st.dirty) {
            st.dirty = false;
        }

        // --- Render ----------------------------------------------------
        rl.BeginDrawing();
        rl.ClearBackground(SURFACE);
        try renderTree(&st, st.app.root.k);
        rl.DrawFPS(@intFromFloat(720 - 90), 8);
        rl.EndDrawing();
    }
}
