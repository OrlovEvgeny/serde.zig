const std = @import("std");
const compat = @import("compat");
const core_serialize = @import("../../core/serialize.zig");
const json_writer = @import("writer.zig");

pub const Options = struct {
    pretty: bool = false,
    indent: u8 = 2,
    /// When true, escape U+2028 (LINE SEPARATOR) and U+2029 (PARAGRAPH SEPARATOR)
    /// as ` ` / ` `. They are valid JSON characters but invalid in
    /// JavaScript string literals; escape when embedding output in HTML <script>.
    escape_js_unsafe: bool = false,
};

pub const SerializeError = error{ OutOfMemory, WriteFailed };

pub fn Serializer(comptime _map: anytype) type {
    return struct {
        const Self = @This();

        out: *compat.Io.Writer,
        depth: u32 = 0,
        options: Options,

        // Each bit tracks whether a nesting level needs a comma before the next element.
        needs_comma: u64 = 0,

        comptime _oob_map: @TypeOf(_map) = _map,

        pub const Error = SerializeError;
        pub const oob_map = _map;

        pub fn init(out: *compat.Io.Writer, opts: Options) Self {
            return .{ .out = out, .options = opts };
        }

        pub fn serializeBool(self: *Self, value: bool) Error!void {
            self.out.writeAll(if (value) "true" else "false") catch return error.WriteFailed;
        }

        pub fn serializeInt(self: *Self, value: anytype) Error!void {
            self.out.print("{d}", .{value}) catch return error.WriteFailed;
        }

        pub fn serializeFloat(self: *Self, value: anytype) Error!void {
            if (std.math.isNan(value)) {
                self.out.writeAll("null") catch return error.WriteFailed;
                return;
            }
            if (std.math.isInf(value)) {
                self.out.writeAll("null") catch return error.WriteFailed;
                return;
            }
            self.out.print("{d}", .{value}) catch return error.WriteFailed;
        }

        pub fn serializeString(self: *Self, value: []const u8) Error!void {
            json_writer.writeJsonStringWith(self.out, value, .{
                .escape_js_unsafe = self.options.escape_js_unsafe,
            }) catch return error.WriteFailed;
        }

        pub fn serializeNull(self: *Self) Error!void {
            self.out.writeAll("null") catch return error.WriteFailed;
        }

        pub fn serializeVoid(self: *Self) Error!void {
            self.out.writeAll("null") catch return error.WriteFailed;
        }

        pub fn beginStruct(self: *Self) Error!StructSerializer(_map) {
            self.out.writeByte('{') catch return error.WriteFailed;
            self.pushLevel();
            return .{ .parent = self };
        }

        pub fn beginArray(self: *Self) Error!ArraySerializer(_map) {
            self.out.writeByte('[') catch return error.WriteFailed;
            self.pushLevel();
            return .{ .parent = self };
        }

        fn pushLevel(self: *Self) void {
            self.depth += 1;
            self.needs_comma &= ~(@as(u64, 1) << @intCast(self.depth));
        }

        fn popLevel(self: *Self) void {
            self.depth -= 1;
        }

        fn writeComma(self: *Self) Error!void {
            const bit = @as(u64, 1) << @intCast(self.depth);
            if (self.needs_comma & bit != 0) {
                self.out.writeByte(',') catch return error.WriteFailed;
            }
            self.needs_comma |= bit;
        }

        fn writeIndent(self: *Self) Error!void {
            if (!self.options.pretty) return;
            self.out.writeByte('\n') catch return error.WriteFailed;
            const spaces = self.depth * self.options.indent;
            for (0..spaces) |_| {
                self.out.writeByte(' ') catch return error.WriteFailed;
            }
        }

        fn writeClosingIndent(self: *Self) Error!void {
            if (!self.options.pretty) return;
            self.out.writeByte('\n') catch return error.WriteFailed;
            const spaces = self.depth * self.options.indent;
            for (0..spaces) |_| {
                self.out.writeByte(' ') catch return error.WriteFailed;
            }
        }
    };
}

pub fn StructSerializer(comptime _map: anytype) type {
    return struct {
        const Self = @This();
        parent: *Serializer(_map),

        pub const Error = SerializeError;

        pub fn serializeField(self: *Self, comptime key: []const u8, value: anytype) Error!void {
            try self.parent.writeComma();
            try self.parent.writeIndent();
            try self.parent.serializeString(key);
            self.parent.out.writeByte(':') catch return error.WriteFailed;
            if (self.parent.options.pretty) {
                self.parent.out.writeByte(' ') catch return error.WriteFailed;
            }
            try core_serialize.serializeSchema(@TypeOf(value), value, self.parent, {}, _map);
        }

        pub fn serializeEntry(self: *Self, key: anytype, value: anytype) Error!void {
            try self.parent.writeComma();
            try self.parent.writeIndent();
            // Quote ordinary integer keys, but let explicit key adapters write
            // their own JSON member names, just as they do for string keys.
            const K = @TypeOf(key);
            if (comptime core_serialize.kindWithMap(K, _map) == .int) {
                self.parent.out.print("\"{d}\"", .{key}) catch return error.WriteFailed;
            } else {
                try core_serialize.serializeSchema(K, key, self.parent, {}, _map);
            }
            self.parent.out.writeByte(':') catch return error.WriteFailed;
            if (self.parent.options.pretty) {
                self.parent.out.writeByte(' ') catch return error.WriteFailed;
            }
            try core_serialize.serializeSchema(@TypeOf(value), value, self.parent, {}, _map);
        }

        pub fn end(self: *Self) Error!void {
            self.parent.popLevel();
            try self.parent.writeClosingIndent();
            self.parent.out.writeByte('}') catch return error.WriteFailed;
        }
    };
}

pub fn ArraySerializer(comptime _map: anytype) type {
    return struct {
        const Self = @This();
        parent: *Serializer(_map),

        pub const Error = SerializeError;

        pub fn serializeBool(self: *Self, value: bool) Error!void {
            try self.writeElement();
            try self.parent.serializeBool(value);
        }
        pub fn serializeInt(self: *Self, value: anytype) Error!void {
            try self.writeElement();
            try self.parent.serializeInt(value);
        }
        pub fn serializeFloat(self: *Self, value: anytype) Error!void {
            try self.writeElement();
            try self.parent.serializeFloat(value);
        }
        pub fn serializeString(self: *Self, value: []const u8) Error!void {
            try self.writeElement();
            try self.parent.serializeString(value);
        }
        pub fn serializeNull(self: *Self) Error!void {
            try self.writeElement();
            try self.parent.serializeNull();
        }
        pub fn serializeVoid(self: *Self) Error!void {
            try self.writeElement();
            try self.parent.serializeVoid();
        }
        pub fn beginArray(self: *Self) Error!Self {
            try self.writeElement();
            return self.parent.beginArray();
        }
        pub fn beginStruct(self: *Self) Error!StructSerializer(_map) {
            try self.writeElement();
            return self.parent.beginStruct();
        }

        pub fn end(self: *Self) Error!void {
            self.parent.popLevel();
            try self.parent.writeClosingIndent();
            self.parent.out.writeByte(']') catch return error.WriteFailed;
        }

        fn writeElement(self: *Self) Error!void {
            try self.parent.writeComma();
            try self.parent.writeIndent();
        }
    };
}

// Tests.

const testing = std.testing;

fn serializeToString(value: anytype, opts: Options) ![]u8 {
    var aw: compat.Io.Writer.Allocating = .init(testing.allocator);
    var ser = Serializer(.{}).init(&aw.writer, opts);
    try core_serialize.serialize(@TypeOf(value), value, &ser, .{});
    return aw.toOwnedSlice();
}

test "serialize bool" {
    const t = try serializeToString(true, .{});
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("true", t);

    const f = try serializeToString(false, .{});
    defer testing.allocator.free(f);
    try testing.expectEqualStrings("false", f);
}

test "serialize int" {
    const s = try serializeToString(@as(i32, -42), .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("-42", s);
}

test "serialize float" {
    const s = try serializeToString(@as(f64, 3.14), .{});
    defer testing.allocator.free(s);
    try testing.expect(s.len > 0);
}

test "serialize string with escapes" {
    const s = try serializeToString(@as([]const u8, "he\"llo"), .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("\"he\\\"llo\"", s);
}

test "serialize null" {
    const s = try serializeToString(@as(?i32, null), .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("null", s);
}

test "serialize struct" {
    const Point = struct { x: i32, y: i32 };
    const s = try serializeToString(Point{ .x = 1, .y = 2 }, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"x\":1,\"y\":2}", s);
}

test "serialize array" {
    const s = try serializeToString([3]i32{ 1, 2, 3 }, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("[1,2,3]", s);
}

test "serialize slice" {
    const data: []const i32 = &.{ 10, 20 };
    const s = try serializeToString(data, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("[10,20]", s);
}

test "serialize enum" {
    const Color = enum { red, green, blue };
    const s = try serializeToString(Color.green, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("\"green\"", s);
}

test "serialize nested struct" {
    const Inner = struct { val: i32 };
    const Outer = struct { name: []const u8, inner: Inner };
    const s = try serializeToString(Outer{ .name = "test", .inner = .{ .val = 42 } }, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"name\":\"test\",\"inner\":{\"val\":42}}", s);
}

test "serialize pretty" {
    const Point = struct { x: i32, y: i32 };
    const s = try serializeToString(Point{ .x = 1, .y = 2 }, .{ .pretty = true, .indent = 2 });
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\n  \"x\": 1,\n  \"y\": 2\n}", s);
}

test "serialize void" {
    const s = try serializeToString({}, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("null", s);
}

test "serialize union with void payload" {
    const Cmd = union(enum) { ping: void, quit: void };
    const s = try serializeToString(Cmd.ping, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("\"ping\"", s);
}

test "serialize union with payload" {
    const Cmd = union(enum) { set: i32, ping: void };
    const s = try serializeToString(Cmd{ .set = 42 }, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"set\":42}", s);
}

test "serialize map with integer key writes the key as a string" {
    var map = compat.initMap(std.AutoHashMap(u32, i32), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, 7, -9);

    const s = try serializeToString(map, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"7\":-9}", s);
}

test "serialize map with integer keys at type limits" {
    inline for (.{
        .{ u32, 0, "{\"0\":true}" },
        .{ u8, std.math.maxInt(u8), "{\"255\":true}" },
        .{ i8, std.math.minInt(i8), "{\"-128\":true}" },
        .{ u64, std.math.maxInt(u64), "{\"18446744073709551615\":true}" },
        .{ i64, std.math.minInt(i64), "{\"-9223372036854775808\":true}" },
        .{ i128, std.math.minInt(i128), "{\"-170141183460469231731687303715884105728\":true}" },
    }) |case| {
        var map = compat.initMap(std.AutoHashMap(case[0], bool), testing.allocator);
        defer compat.deinitMap(&map, testing.allocator);
        try compat.putMap(&map, testing.allocator, case[1], true);

        const s = try serializeToString(map, .{});
        defer testing.allocator.free(s);
        try testing.expectEqualStrings(case[2], s);
    }
}

test "serialize map with integer key pretty" {
    var map = compat.initMap(std.AutoHashMap(u32, i32), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, 7, -9);

    const s = try serializeToString(map, .{ .pretty = true, .indent = 2 });
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\n  \"7\": -9\n}", s);
}

test "serialize nested integer-keyed maps" {
    var inner = compat.initMap(std.AutoHashMap(u8, bool), testing.allocator);
    defer compat.deinitMap(&inner, testing.allocator);
    try compat.putMap(&inner, testing.allocator, 2, true);
    var outer = compat.initMap(std.AutoHashMap(u8, std.AutoHashMap(u8, bool)), testing.allocator);
    defer compat.deinitMap(&outer, testing.allocator);
    try compat.putMap(&outer, testing.allocator, 1, inner);

    const s = try serializeToString(outer, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"1\":{\"2\":true}}", s);
}

test "serialize struct with integer-keyed map field" {
    const Doc = struct { ids: std.AutoHashMap(u32, i32) };
    var map = compat.initMap(std.AutoHashMap(u32, i32), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, 7, -9);

    const s = try serializeToString(Doc{ .ids = map }, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"ids\":{\"7\":-9}}", s);
}

test "serialize map with string key is unchanged" {
    var map = compat.initMap(std.StringHashMap(i32), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, "a b", 1);

    const s = try serializeToString(map, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("{\"a b\":1}", s);
}
