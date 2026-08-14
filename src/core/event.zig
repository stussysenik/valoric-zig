//! The recorded event. Integers only — floats are unrepresentable by construction.
//! Faithful port of valoric-typescript/core/src/event.rs.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Who wrote the event.
pub const Writer = enum {
    human, golem, import,

    pub fn asStr(self: Writer) []const u8 {
        return switch (self) {
            .human => "human", .golem => "golem", .import => "import",
        };
    }

    pub fn fromStr(s: []const u8) !Writer {
        if (std.mem.eql(u8, s, "human")) return .human;
        if (std.mem.eql(u8, s, "golem")) return .golem;
        if (std.mem.eql(u8, s, "import")) return .import;
        return error.UnknownWriter;
    }
};

/// The closed set of event kinds.
pub const Kind = enum {
    set, mark_open, mark_close, remove,

    pub fn asStr(self: Kind) []const u8 {
        return switch (self) {
            .set => "set", .mark_open => "mark_open",
            .mark_close => "mark_close", .remove => "remove",
        };
    }

    pub fn fromStr(s: []const u8) !Kind {
        if (std.mem.eql(u8, s, "set")) return .set;
        if (std.mem.eql(u8, s, "mark_open")) return .mark_open;
        if (std.mem.eql(u8, s, "mark_close")) return .mark_close;
        if (std.mem.eql(u8, s, "remove")) return .remove;
        return error.UnknownKind;
    }
};

/// What the event says, addressed to a path.
pub const Payload = struct {
    path: []const u8,
    fields: std.StringHashMap(?i64),
    allocator: Allocator,

    pub fn init(allocator: Allocator, path: []const u8) !Payload {
        return .{
            .path = try allocator.dupe(u8, path),
            .fields = std.StringHashMap(?i64).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Payload) void {
        self.allocator.free(self.path);
        var it = self.fields.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.fields.deinit();
    }

    pub fn clone(self: *const Payload, allocator: Allocator) !Payload {
        var p = try init(allocator, self.path);
        var it = self.fields.iterator();
        while (it.next()) |entry| {
            const k = try allocator.dupe(u8, entry.key_ptr.*);
            try p.fields.put(k, entry.value_ptr.*);
        }
        return p;
    }

    pub fn with(self: *Payload, key: []const u8, value: i64) !void {
        const k = try self.allocator.dupe(u8, key);
        try self.fields.put(k, value);
    }

    pub fn absent(self: *Payload, key: []const u8) !void {
        const k = try self.allocator.dupe(u8, key);
        try self.fields.put(k, null);
    }

    pub fn check(self: *const Payload, kind: Kind) !void {
        var it = self.fields.iterator();
        while (it.next()) |entry| {
            switch (kind) {
                .set => if (entry.value_ptr.* == null) return error.FieldMustBeIntegerOnSet,
                .remove => if (entry.value_ptr.* != null) return error.FieldMustBeNullOnRemove,
                .mark_open, .mark_close => {},
            }
        }
    }
};

/// One recorded fact. `t` is injected wall-clock ms and is never read by the fold.
pub const Event = struct {
    seq: u64,
    t: u64,
    w: Writer,
    kind: Kind,
    payload: Payload,

    pub fn deinit(self: *Event) void {
        self.payload.deinit();
    }
};

const testing = std.testing;

test "Writer round-trips" {
    try testing.expectEqual(Writer.human, try Writer.fromStr("human"));
    try testing.expectEqual(Writer.golem, try Writer.fromStr("golem"));
    try testing.expectEqual(Writer.import, try Writer.fromStr("import"));
    try testing.expectError(error.UnknownWriter, Writer.fromStr("unknown"));
}

test "Kind round-trips" {
    try testing.expectEqual(Kind.set, try Kind.fromStr("set"));
    try testing.expectEqual(Kind.mark_open, try Kind.fromStr("mark_open"));
    try testing.expectEqual(Kind.mark_close, try Kind.fromStr("mark_close"));
    try testing.expectEqual(Kind.remove, try Kind.fromStr("remove"));
    try testing.expectError(error.UnknownKind, Kind.fromStr("unknown"));
}

test "Payload.check" {
    var p = try Payload.init(testing.allocator, "a");
    defer p.deinit();
    try p.with("x", 1);
    try p.check(.set);

    var p2 = try Payload.init(testing.allocator, "a");
    defer p2.deinit();
    try p2.absent("x");
    try testing.expectError(error.FieldMustBeIntegerOnSet, p2.check(.set));
}
