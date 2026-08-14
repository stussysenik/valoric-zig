//! Canonical JSON serialization and SHA-256 hashing.

const std = @import("std");
const crypto = std.crypto;
const Allocator = std.mem.Allocator;

pub const Json = union(enum) {
    null: void,
    bool: bool,
    int: i64,
    string: []const u8,
    array: []Json,
    object: std.StringHashMap(Json),

    pub fn deinit(self: *Json, allocator: Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |*item| item.deinit(allocator);
                allocator.free(arr);
            },
            .object => |obj| {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                var mut_obj = @constCast(&obj);
                mut_obj.deinit();
            },
            else => {},
        }
    }
};

pub fn serialize(json: Json, allocator: Allocator) ![]u8 {
    var buf2 = std.ArrayList(u8).empty;
    try writeCanonical(json, &buf2, allocator);
    return buf2.toOwnedSlice(allocator);
}

fn writeCanonical(json: Json, buf: *std.ArrayList(u8), allocator: Allocator) !void {
    switch (json) {
        .null => try buf.appendSlice(allocator, "null"),
        .bool => |b| try buf.appendSlice(allocator, if (b) "true" else "false"),
        .int => |i| {
            const num = try std.fmt.allocPrint(allocator, "{d}", .{i});
            defer allocator.free(num);
            try buf.appendSlice(allocator, num);
        },
        .string => |s| {
            try buf.appendSlice(allocator, "\"");
            for (s) |c| {
                switch (c) {
                    '"' => try buf.appendSlice(allocator, "\\\""),
                    '\\' => try buf.appendSlice(allocator, "\\\\"),
                    '\n' => try buf.appendSlice(allocator, "\\n"),
                    '\r' => try buf.appendSlice(allocator, "\\r"),
                    '\t' => try buf.appendSlice(allocator, "\\t"),
                    else => {
                        if (std.ascii.isControl(c)) {
                            const esc = try std.fmt.allocPrint(allocator, "\\u{x:04}", .{c});
                            defer allocator.free(esc);
                            try buf.appendSlice(allocator, esc);
                        } else {
                            try buf.append(allocator, c);
                        }
                    },
                }
            }
            try buf.appendSlice(allocator, "\"");
        },
        .array => |arr| {
            try buf.appendSlice(allocator, "[");
            for (0..arr.len) |i| {
                if (i > 0) try buf.appendSlice(allocator, ",");
                try writeCanonical(arr[i], buf, allocator);
            }
            try buf.appendSlice(allocator, "]");
        },
        .object => |*obj| {
            try buf.appendSlice(allocator, "{");
            var keys = std.ArrayList([]const u8).empty;
            defer {
                for (keys.items) |k| allocator.free(k);
                keys.deinit(allocator);
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = try allocator.dupe(u8, entry.key_ptr.*);
                try keys.append(allocator, k);
            }
            const Ctx = struct {
                pub fn less(_: @This(), a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            };
            std.sort.insertion([]const u8, keys.items, Ctx{}, Ctx.less);
            for (keys.items, 0..) |k, i| {
                if (i > 0) try buf.appendSlice(allocator, ",");
                try writeCanonical(.{ .string = k }, buf, allocator);
                try buf.appendSlice(allocator, ":");
                const val = obj.get(k) orelse return error.MissingKey;
                try writeCanonical(val, buf, allocator);
            }
            try buf.appendSlice(allocator, "}");
        },
    }
}

pub fn sha256(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    var hex: [64]u8 = undefined;
    for (digest, 0..) |byte, i| {
        hex[i * 2] = hexChar(byte >> 4);
        hex[i * 2 + 1] = hexChar(byte & 0x0f);
    }
    return hex;
}

fn hexChar(nibble: u8) u8 {
    return if (nibble < 10) '0' + nibble else 'a' + (nibble - 10);
}

const MAX_PARSE_DEPTH: usize = 128;

pub fn parse(s: []const u8, allocator: Allocator) !Json {
    const value = try std.json.parseFromSlice(std.json.Value, allocator, s, .{});
    defer value.deinit();
    return try jsonFromStd(value.value, allocator);
}

fn jsonFromStd(value: std.json.Value, allocator: Allocator) !Json {
    return switch (value) {
        .null => Json{ .null = {} },
        .bool => |b| Json{ .bool = b },
        .integer => |i| Json{ .int = i },
        .float, .number_string => return error.FloatsRejected,
        .string => |s| Json{ .string = try allocator.dupe(u8, s) },
        .array => |arr| {
            var items = try allocator.alloc(Json, arr.items.len);
            for (arr.items, 0..) |item, i| items[i] = try jsonFromStd(item, allocator);
            return Json{ .array = items };
        },
        .object => |obj| {
            var map = std.StringHashMap(Json).init(allocator);
            var it = obj.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                const val = try jsonFromStd(entry.value_ptr.*, allocator);
                try map.put(key, val);
            }
            return Json{ .object = map };
        },
    };
}

const Event = @import("event.zig").Event;
const Writer = @import("event.zig").Writer;
const Kind = @import("event.zig").Kind;
const Payload = @import("event.zig").Payload;

pub fn eventToJson(event: *const Event, allocator: Allocator) !Json {
    var map = std.StringHashMap(Json).init(allocator);
    try map.put(try allocator.dupe(u8, "seq"), Json{ .int = @as(i64, @intCast(event.seq)) });
    try map.put(try allocator.dupe(u8, "t"), Json{ .int = @as(i64, @intCast(event.t)) });
    try map.put(try allocator.dupe(u8, "w"), Json{ .string = try allocator.dupe(u8, event.w.asStr()) });
    try map.put(try allocator.dupe(u8, "kind"), Json{ .string = try allocator.dupe(u8, event.kind.asStr()) });
    try map.put(try allocator.dupe(u8, "payload"), try payloadToJson(&event.payload, allocator));
    return Json{ .object = map };
}

pub fn eventFromJson(json: *const Json, allocator: Allocator) !Event {
    const map = switch (json.*) {
        .object => |m| m,
        else => return error.ExpectedObject,
    };

    const seq = switch (map.get("seq") orelse return error.MissingField) {
        .int => |i| @as(u64, @intCast(i)),
        else => return error.InvalidField,
    };

    const t = switch (map.get("t") orelse return error.MissingField) {
        .int => |i| @as(u64, @intCast(i)),
        else => return error.InvalidField,
    };

    const w_str = switch (map.get("w") orelse return error.MissingField) {
        .string => |s| s,
        else => return error.InvalidField,
    };
    const w = try Writer.fromStr(w_str);

    const kind_str = switch (map.get("kind") orelse return error.MissingField) {
        .string => |s| s,
        else => return error.InvalidField,
    };
    const kind = try Kind.fromStr(kind_str);

    const payload_json = map.get("payload") orelse return error.MissingField;
    const payload = try payloadFromJson(&payload_json, allocator);
    try payload.check(kind);

    return .{ .seq = seq, .t = t, .w = w, .kind = kind, .payload = payload };
}

pub fn payloadToJson(payload: *const Payload, allocator: Allocator) !Json {
    var map = std.StringHashMap(Json).init(allocator);
    try map.put(try allocator.dupe(u8, "path"), Json{ .string = try allocator.dupe(u8, payload.path) });

    var fields_map = std.StringHashMap(Json).init(allocator);
    var it = payload.fields.iterator();
    while (it.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        const val = if (entry.value_ptr.*) |v| Json{ .int = v } else Json{ .null = {} };
        try fields_map.put(key, val);
    }
    try map.put(try allocator.dupe(u8, "fields"), Json{ .object = fields_map });
    return Json{ .object = map };
}

pub fn payloadFromJson(json: *const Json, allocator: Allocator) !Payload {
    const map = switch (json.*) {
        .object => |m| m,
        else => return error.ExpectedObject,
    };

    const path = switch (map.get("path") orelse return error.MissingField) {
        .string => |s| try allocator.dupe(u8, s),
        else => return error.InvalidField,
    };

    const fields_json = map.get("fields") orelse return error.MissingField;
    const fields_map = switch (fields_json) {
        .object => |m| m,
        else => return error.ExpectedObject,
    };

    var fields = std.StringHashMap(?i64).init(allocator);
    var it = fields_map.iterator();
    while (it.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        const val: ?i64 = switch (entry.value_ptr.*) {
            .int => |i| i,
            .null => null,
            else => return error.InvalidField,
        };
        try fields.put(key, val);
    }

    return .{ .path = path, .fields = fields, .allocator = allocator };
}

pub fn serializeLog(events: []const Event, allocator: Allocator) ![]u8 {
    var parts = std.ArrayList([]u8).empty;
    defer {
        for (parts.items) |s| allocator.free(s);
        parts.deinit(allocator);
    }
    for (events) |*event| {
        var json = try eventToJson(event, allocator);
        defer json.deinit(allocator);
        const s = try serialize(json, allocator);
        try parts.append(allocator, s);
    }
    return std.mem.join(allocator, "\n", parts.items);
}

pub fn parseLog(s: []const u8, allocator: Allocator) ![]Event {
    var events = std.ArrayList(Event).empty;
    var it = std.mem.splitSequence(u8, s, "\n");
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var json = parse(trimmed, allocator) catch break;
        defer json.deinit(allocator);
        const event = eventFromJson(&json, allocator) catch break;
        try events.append(allocator, event);
    }
    return events.toOwnedSlice(allocator);
}

const testing = std.testing;

test "serialize primitives" {
    const s1 = try serialize(Json{ .null = {} }, testing.allocator);
    defer testing.allocator.free(s1);
    try testing.expectEqualStrings("null", s1);

    const s2 = try serialize(Json{ .bool = true }, testing.allocator);
    defer testing.allocator.free(s2);
    try testing.expectEqualStrings("true", s2);

    const s3 = try serialize(Json{ .int = 42 }, testing.allocator);
    defer testing.allocator.free(s3);
    try testing.expectEqualStrings("42", s3);

    const s4 = try serialize(Json{ .string = "hello" }, testing.allocator);
    defer testing.allocator.free(s4);
    try testing.expectEqualStrings("\"hello\"", s4);
}

test "sha256 hello" {
    const hash = sha256("hello");
    const expected = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
    for (hash, 0..) |c, i| {
        try testing.expectEqual(expected[i], c);
    }
}
