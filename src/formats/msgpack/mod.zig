//! MessagePack serialization and deserialization.
//!
//! Compact binary format. Serialize with `toSlice` / `toWriter`, and
//! deserialize with `fromSlice` / `fromReader`.
//! Integer map keys are decoded as decimal text before conversion to the target
//! key type. In a string-keyed map, wire keys 7 and "7" denote the same entry;
//! as with other duplicate map keys, the last value wins.
//! Typed map/array nesting is limited to 256 by default. Use
//! `fromSliceWith` for trusted input requiring a different limit.

const std = @import("std");
const compat = @import("compat");
const serializer_mod = @import("serializer.zig");
const deserializer_mod = @import("deserializer.zig");
const core_serialize = @import("../../core/serialize.zig");
const core_deserialize = @import("../../core/deserialize.zig");

pub const Serializer = serializer_mod.Serializer;
pub const Deserializer = deserializer_mod.Deserializer;
pub const DeserializeOptions = deserializer_mod.Options;

/// Serialize a value to a MessagePack byte slice. Caller owns the returned memory.
pub fn toSlice(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var aw: compat.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var ser = Serializer.init(&aw.writer, allocator);
    try core_serialize.serialize(@TypeOf(value), value, &ser, .{});
    return aw.toOwnedSlice();
}

/// Serialize a value to a null-terminated MessagePack byte slice. Caller owns the returned memory.
pub fn toSliceAlloc(allocator: std.mem.Allocator, value: anytype) ![:0]u8 {
    const bytes = try toSlice(allocator, value);
    defer allocator.free(bytes);
    const result = try allocator.allocSentinel(u8, bytes.len, 0);
    @memcpy(result, bytes);
    return result;
}

/// Serialize a value to a writer in MessagePack format.
///
/// Containers whose length is known up front are streamed straight to `writer`
/// rather than staged in memory, so a serialization error can leave a partially
/// written value behind. Write into a buffer first if the sink must only ever
/// see complete documents.
pub fn toWriter(allocator: std.mem.Allocator, writer: *compat.Io.Writer, value: anytype) !void {
    var ser = Serializer.init(writer, allocator);
    try core_serialize.serialize(@TypeOf(value), value, &ser, .{});
}

// Schema-aware API.

/// Serialize a value to a MessagePack byte slice with an external schema.
pub fn toSliceSchema(allocator: std.mem.Allocator, value: anytype, comptime schema: anytype) ![]u8 {
    var aw: compat.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var ser = Serializer.init(&aw.writer, allocator);
    try core_serialize.serializeSchema(@TypeOf(value), value, &ser, schema, .{});
    return aw.toOwnedSlice();
}

/// Serialize a value to a writer in MessagePack format with an external schema.
/// Streams like `toWriter`, with the same partial-write caveat.
pub fn toWriterSchema(allocator: std.mem.Allocator, writer: *compat.Io.Writer, value: anytype, comptime schema: anytype) !void {
    var ser = Serializer.init(writer, allocator);
    try core_serialize.serializeSchema(@TypeOf(value), value, &ser, schema, .{});
}

/// Deserialize a value of type T from a MessagePack byte slice with an external schema.
pub fn fromSliceSchema(comptime T: type, allocator: std.mem.Allocator, input: []const u8, comptime schema: anytype) !T {
    return fromSliceWithSchema(T, allocator, input, .{}, schema);
}

/// Deserialize with explicit depth options and an external schema.
pub fn fromSliceWithSchema(comptime T: type, allocator: std.mem.Allocator, input: []const u8, options: DeserializeOptions, comptime schema: anytype) !T {
    var deser = Deserializer.initWith(input, options);
    const result = try core_deserialize.deserializeSchema(T, allocator, &deser, schema, .{});
    errdefer core_deserialize.freeAllocatedSchema(T, result, allocator, schema);
    if (deser.pos != deser.input.len) return error.TrailingData;
    return result;
}

/// Deserialize from a reader with an external schema.
pub fn fromReaderSchema(comptime T: type, allocator: std.mem.Allocator, reader: *compat.Io.Reader, comptime schema: anytype) !T {
    const buf = try readAll(allocator, reader);
    defer allocator.free(buf);
    return fromSliceSchema(T, allocator, buf, schema);
}

/// Deserialize a value of type T from a MessagePack byte slice.
/// Allocates copies of all strings and slices. Use an ArenaAllocator for easy cleanup.
pub fn fromSlice(comptime T: type, allocator: std.mem.Allocator, input: []const u8) !T {
    return fromSliceWith(T, allocator, input, .{});
}

/// Deserialize with explicit depth options.
pub fn fromSliceWith(comptime T: type, allocator: std.mem.Allocator, input: []const u8, options: DeserializeOptions) !T {
    var deser = Deserializer.initWith(input, options);
    const result = try core_deserialize.deserialize(T, allocator, &deser, .{});
    errdefer core_deserialize.freeAllocated(T, result, allocator);
    if (deser.pos != deser.input.len) return error.TrailingData;
    return result;
}

/// Deserialize a value of type T from a reader.
pub fn fromReader(comptime T: type, allocator: std.mem.Allocator, reader: *compat.Io.Reader) !T {
    const buf = try readAll(allocator, reader);
    defer allocator.free(buf);
    return fromSlice(T, allocator, buf);
}

/// Deserialize a value of type T from a file path.
pub fn fromFilePath(comptime T: type, allocator: std.mem.Allocator, path: []const u8) !T {
    const content = try compat.readFileAlloc(allocator, path, 10 * 1024 * 1024);
    defer allocator.free(content);
    return fromSlice(T, allocator, content);
}

fn readAll(allocator: std.mem.Allocator, reader: *compat.Io.Reader) ![]u8 {
    return reader.allocRemaining(allocator, compat.Io.Limit.limited(10 * 1024 * 1024)) catch return error.ReadFailed;
}

const CoreValue = @import("../../core/value.zig").Value;

/// Convert any Zig value to a format-agnostic dynamic Value.
pub fn toValue(allocator: std.mem.Allocator, value: anytype) !CoreValue {
    return CoreValue.fromAny(@TypeOf(value), value, allocator);
}

/// Convert a dynamic Value back to a typed Zig value.
pub fn fromValue(comptime T: type, allocator: std.mem.Allocator, value: CoreValue) !T {
    return value.toType(T, allocator);
}

/// Parse into a result that owns a separate arena. Release it with `.deinit()`.
pub fn fromSliceManaged(comptime T: type, allocator: std.mem.Allocator, input: []const u8) !@import("../../core/parsed.zig").Parsed(T) {
    return fromSliceManagedSchema(T, allocator, input, {});
}

/// Parse with an external schema into an owning result.
pub fn fromSliceManagedSchema(comptime T: type, allocator: std.mem.Allocator, input: []const u8, comptime schema: anytype) !@import("../../core/parsed.zig").Parsed(T) {
    return @import("../../core/parsed.zig").parse(T, allocator, input, schema, @This());
}

// Tests.

const testing = std.testing;

test "roundtrip bool" {
    const bytes = try toSlice(testing.allocator, true);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(bool, testing.allocator, bytes);
    try testing.expectEqual(true, val);
}

test "roundtrip int" {
    const bytes = try toSlice(testing.allocator, @as(i32, -42));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(i32, testing.allocator, bytes);
    try testing.expectEqual(@as(i32, -42), val);
}

test "roundtrip u8" {
    const bytes = try toSlice(testing.allocator, @as(u8, 200));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(u8, testing.allocator, bytes);
    try testing.expectEqual(@as(u8, 200), val);
}

test "roundtrip u64 large" {
    const v: u64 = 0xdeadbeefcafe1234;
    const bytes = try toSlice(testing.allocator, v);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(u64, testing.allocator, bytes);
    try testing.expectEqual(v, val);
}

test "roundtrip zero" {
    const bytes = try toSlice(testing.allocator, @as(i32, 0));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(i32, testing.allocator, bytes);
    try testing.expectEqual(@as(i32, 0), val);
}

test "roundtrip string" {
    const bytes = try toSlice(testing.allocator, @as([]const u8, "hello world"));
    defer testing.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice([]const u8, arena.allocator(), bytes);
    try testing.expectEqualStrings("hello world", val);
}

test "roundtrip empty string" {
    const bytes = try toSlice(testing.allocator, @as([]const u8, ""));
    defer testing.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice([]const u8, arena.allocator(), bytes);
    try testing.expectEqualStrings("", val);
}

test "roundtrip float32" {
    const bytes = try toSlice(testing.allocator, @as(f32, 1.5));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(f32, testing.allocator, bytes);
    try testing.expect(@abs(val - 1.5) < 0.001);
}

test "roundtrip float64" {
    const bytes = try toSlice(testing.allocator, @as(f64, 3.14));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(f64, testing.allocator, bytes);
    try testing.expect(@abs(val - 3.14) < 0.001);
}

test "roundtrip optional present" {
    const bytes = try toSlice(testing.allocator, @as(?i32, 42));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(?i32, testing.allocator, bytes);
    try testing.expectEqual(@as(?i32, 42), val);
}

test "roundtrip optional null" {
    const bytes = try toSlice(testing.allocator, @as(?i32, null));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(?i32, testing.allocator, bytes);
    try testing.expectEqual(@as(?i32, null), val);
}

test "roundtrip struct" {
    const Point = struct { x: i32, y: i32 };
    const bytes = try toSlice(testing.allocator, Point{ .x = 10, .y = 20 });
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Point, testing.allocator, bytes);
    try testing.expectEqual(@as(i32, 10), val.x);
    try testing.expectEqual(@as(i32, 20), val.y);
}

test "roundtrip nested struct" {
    const Inner = struct { val: i32 };
    const Outer = struct { name: []const u8, inner: Inner };

    const bytes = try toSlice(testing.allocator, Outer{ .name = "test", .inner = .{ .val = 42 } });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(Outer, arena.allocator(), bytes);
    try testing.expectEqualStrings("test", val.name);
    try testing.expectEqual(@as(i32, 42), val.inner.val);
}

test "known-length nested containers" {
    const Entry = struct {
        name: []const u8,
        values: []const u16,
    };
    const Document = struct {
        entries: []const Entry,
    };
    const document = Document{ .entries = &.{
        .{ .name = "first", .values = &.{ 1, 2, 3 } },
        .{ .name = "second", .values = &.{ 4, 5 } },
    } };

    const bytes = try toSlice(testing.allocator, document);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{
        0x81, 0xa7, 'e',  'n',  't',  'r', 'i',  'e',  's',
        0x92, 0x82, 0xa4, 'n',  'a',  'm', 'e',  0xa5, 'f',
        'i',  'r',  's',  't',  0xa6, 'v', 'a',  'l',  'u',
        'e',  's',  0x93, 1,    2,    3,   0x82, 0xa4, 'n',
        'a',  'm',  'e',  0xa6, 's',  'e', 'c',  'o',  'n',
        'd',  0xa6, 'v',  'a',  'l',  'u', 'e',  's',  0x92,
        4,    5,
    }, bytes);
}

test "roundtrip nested containers" {
    const Entry = struct {
        name: []const u8,
        values: []const i32,
    };
    const Document = struct {
        entries: []const Entry,
    };
    const document = Document{ .entries = &.{
        .{ .name = "first", .values = &.{ 1, 2, 3 } },
        .{ .name = "second", .values = &.{ 4, 5 } },
    } };

    const bytes = try toSlice(testing.allocator, document);
    defer testing.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decoded = try fromSlice(Document, arena.allocator(), bytes);
    try testing.expectEqualDeep(document, decoded);
}

test "known-length array16" {
    const values: [16]u8 = @splat(0);
    const bytes = try toSlice(testing.allocator, values);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 0xdc, 0, 16 }, bytes[0..3]);
}

test "roundtrip struct with optional field" {
    const Config = struct {
        name: []const u8,
        retries: ?i32 = null,
    };

    const bytes = try toSlice(testing.allocator, Config{ .name = "app", .retries = null });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(Config, arena.allocator(), bytes);
    try testing.expectEqualStrings("app", val.name);
    try testing.expectEqual(@as(?i32, null), val.retries);
}

test "roundtrip slice of ints" {
    const data: []const i32 = &.{ 1, 2, 3, 4 };
    const bytes = try toSlice(testing.allocator, data);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice([]const i32, arena.allocator(), bytes);
    try testing.expectEqualDeep(data, val);
}

test "roundtrip empty slice" {
    const data: []const i32 = &.{};
    const bytes = try toSlice(testing.allocator, data);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice([]const i32, arena.allocator(), bytes);
    try testing.expectEqual(@as(usize, 0), val.len);
}

test "roundtrip array" {
    const bytes = try toSlice(testing.allocator, [3]i32{ 10, 20, 30 });
    defer testing.allocator.free(bytes);
    const val = try fromSlice([3]i32, testing.allocator, bytes);
    try testing.expectEqual([3]i32{ 10, 20, 30 }, val);
}

test "roundtrip enum" {
    const Color = enum { red, green, blue };
    const bytes = try toSlice(testing.allocator, Color.blue);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Color, testing.allocator, bytes);
    try testing.expectEqual(Color.blue, val);
}

test "roundtrip union void variant" {
    const Cmd = union(enum) { ping: void, quit: void };
    const bytes = try toSlice(testing.allocator, Cmd.ping);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Cmd, testing.allocator, bytes);
    try testing.expectEqual(Cmd.ping, val);
}

test "roundtrip union with payload" {
    const Cmd = union(enum) { set: i32, ping: void };
    const bytes = try toSlice(testing.allocator, Cmd{ .set = 99 });
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Cmd, testing.allocator, bytes);
    try testing.expectEqual(Cmd{ .set = 99 }, val);
}

test "roundtrip struct with serde rename" {
    const User = struct {
        id: u64,
        first_name: []const u8,

        const opts = @import("../../core/options.zig");
        pub const serde = .{
            .rename = .{ .id = "user_id" },
            .rename_all = opts.NamingConvention.camel_case,
        };
    };

    const bytes = try toSlice(testing.allocator, User{ .id = 1, .first_name = "Alice" });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(User, arena.allocator(), bytes);
    try testing.expectEqual(@as(u64, 1), val.id);
    try testing.expectEqualStrings("Alice", val.first_name);
}

test "roundtrip struct with skip" {
    const opts = @import("../../core/options.zig");
    const Secret = struct {
        name: []const u8,
        token: []const u8 = "",

        pub const serde = .{
            .skip = .{
                .token = opts.SkipMode.always,
            },
        };
    };

    const bytes = try toSlice(testing.allocator, Secret{ .name = "test", .token = "secret123" });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(Secret, arena.allocator(), bytes);
    try testing.expectEqualStrings("test", val.name);
    try testing.expectEqualStrings("", val.token);
}

test "roundtrip struct with default" {
    const Config = struct {
        name: []const u8,
        retries: i32 = 3,
    };

    // Serialize only the name field by encoding manually
    // (the default won't be serialized if we use a struct with both fields).
    // Actually, both fields serialize. On deser, if retries is present, it's read.
    const bytes = try toSlice(testing.allocator, Config{ .name = "app", .retries = 5 });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(Config, arena.allocator(), bytes);
    try testing.expectEqualStrings("app", val.name);
    try testing.expectEqual(@as(i32, 5), val.retries);
}

test "roundtrip empty struct" {
    const Empty = struct {};
    const bytes = try toSlice(testing.allocator, Empty{});
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Empty, testing.allocator, bytes);
    _ = val;
}

test "roundtrip slice of structs" {
    const Item = struct { id: i32 };
    const items: []const Item = &.{ .{ .id = 1 }, .{ .id = 2 } };
    const bytes = try toSlice(testing.allocator, items);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice([]const Item, arena.allocator(), bytes);
    try testing.expectEqual(@as(usize, 2), val.len);
    try testing.expectEqual(@as(i32, 1), val[0].id);
    try testing.expectEqual(@as(i32, 2), val[1].id);
}

test "roundtrip max int values" {
    const max_u64 = std.math.maxInt(u64);
    const bytes = try toSlice(testing.allocator, max_u64);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(u64, testing.allocator, bytes);
    try testing.expectEqual(max_u64, val);
}

test "roundtrip min int values" {
    const min_i64 = std.math.minInt(i64);
    const bytes = try toSlice(testing.allocator, @as(i64, min_i64));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(i64, testing.allocator, bytes);
    try testing.expectEqual(@as(i64, min_i64), val);
}

test "roundtrip nan float" {
    const bytes = try toSlice(testing.allocator, std.math.nan(f64));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(f64, testing.allocator, bytes);
    try testing.expect(std.math.isNan(val));
}

test "roundtrip inf float" {
    const bytes = try toSlice(testing.allocator, std.math.inf(f64));
    defer testing.allocator.free(bytes);
    const val = try fromSlice(f64, testing.allocator, bytes);
    try testing.expect(std.math.isInf(val));
}

test "toWriter API" {
    var aw: compat.Io.Writer.Allocating = .init(testing.allocator);
    try toWriter(testing.allocator, &aw.writer, @as(i32, 42));
    const bytes = aw.toOwnedSlice() catch unreachable;
    defer testing.allocator.free(bytes);
    const val = try fromSlice(i32, testing.allocator, bytes);
    try testing.expectEqual(@as(i32, 42), val);
}

test "binary data roundtrip" {
    var aw: compat.Io.Writer.Allocating = .init(testing.allocator);
    var ser = serializer_mod.Serializer.init(&aw.writer, testing.allocator);
    try ser.serializeBytes("binary\x00data");
    const bytes = aw.toOwnedSlice() catch unreachable;
    defer testing.allocator.free(bytes);

    var deser = deserializer_mod.Deserializer.init(bytes);
    const result = try deser.deserializeBytes(testing.allocator);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("binary\x00data", result);
}

test "deeply nested struct" {
    const Level3 = struct { val: i32 };
    const Level2 = struct { inner: Level3 };
    const Level1 = struct { inner: Level2 };

    const data = Level1{ .inner = .{ .inner = .{ .val = 7 } } };
    const bytes = try toSlice(testing.allocator, data);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Level1, testing.allocator, bytes);
    try testing.expectEqual(@as(i32, 7), val.inner.inner.val);
}

test "toSliceAlloc null-terminated" {
    const bytes = try toSliceAlloc(testing.allocator, @as(i32, 42));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(u8, 0), bytes.ptr[bytes.len]);
    const val = try fromSlice(i32, testing.allocator, bytes);
    try testing.expectEqual(@as(i32, 42), val);
}

test "toValue and fromValue" {
    const Point = struct { x: i32, y: i32 };
    const v = try toValue(testing.allocator, Point{ .x = 10, .y = 20 });
    defer v.deinit(testing.allocator);
    const result = try fromValue(Point, testing.allocator, v);
    try testing.expectEqual(@as(i32, 10), result.x);
    try testing.expectEqual(@as(i32, 20), result.y);
}

test "fromReader" {
    const bytes = try toSlice(testing.allocator, @as(i32, 42));
    defer testing.allocator.free(bytes);
    var reader: compat.Io.Reader = .fixed(bytes);
    const val = try fromReader(i32, testing.allocator, &reader);
    try testing.expectEqual(@as(i32, 42), val);
}

test "known-length union headers" {
    const opts = @import("../../core/options.zig");

    const External = union(enum) { ping: void, set: i32 };
    const ext = try toSlice(testing.allocator, External{ .set = 5 });
    defer testing.allocator.free(ext);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0xa3, 's', 'e', 't', 5 }, ext);

    const Internal = union(enum) {
        ping: void,
        pair: struct { a: u8, b: u8 },

        pub const serde = .{ .tag = opts.UnionTag.internal, .tag_field = "type" };
    };
    const internal_ping: Internal = .ping;
    const int_void = try toSlice(testing.allocator, internal_ping);
    defer testing.allocator.free(int_void);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0xa4, 't', 'y', 'p', 'e', 0xa4, 'p', 'i', 'n', 'g' }, int_void);

    const int_pair = try toSlice(testing.allocator, Internal{ .pair = .{ .a = 1, .b = 2 } });
    defer testing.allocator.free(int_pair);
    try testing.expectEqual(@as(u8, 0x83), int_pair[0]);

    const Adjacent = union(enum) {
        ping: void,
        data: i32,

        pub const serde = .{ .tag = opts.UnionTag.adjacent, .tag_field = "t", .content_field = "c" };
    };
    const adjacent_ping: Adjacent = .ping;
    const adj_void = try toSlice(testing.allocator, adjacent_ping);
    defer testing.allocator.free(adj_void);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0xa1, 't', 0xa4, 'p', 'i', 'n', 'g' }, adj_void);

    const adj_data = try toSlice(testing.allocator, Adjacent{ .data = 42 });
    defer testing.allocator.free(adj_data);
    try testing.expectEqualSlices(u8, &.{ 0x82, 0xa1, 't', 0xa4, 'd', 'a', 't', 'a', 0xa1, 'c', 42 }, adj_data);
}

test "known-length map header" {
    var map = compat.initMap(std.StringHashMap(u8), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, "k", 1);

    const bytes = try toSlice(testing.allocator, map);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0xa1, 'k', 1 }, bytes);

    var empty = compat.initMap(std.StringHashMap(u8), testing.allocator);
    defer compat.deinitMap(&empty, testing.allocator);
    const empty_bytes = try toSlice(testing.allocator, empty);
    defer testing.allocator.free(empty_bytes);
    try testing.expectEqualSlices(u8, &.{0x80}, empty_bytes);
}

test "roundtrip union internal tagging" {
    const opts = @import("../../core/options.zig");
    const Command = union(enum) {
        ping: void,
        execute: struct { query: []const u8 },

        pub const serde = .{
            .tag = opts.UnionTag.internal,
            .tag_field = "type",
        };
    };

    const ping: Command = .ping;
    const bytes1 = try toSlice(testing.allocator, ping);
    defer testing.allocator.free(bytes1);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const deser1 = try fromSlice(Command, arena.allocator(), bytes1);
    try testing.expectEqual(Command.ping, deser1);

    const exec: Command = .{ .execute = .{ .query = "SELECT 1" } };
    const bytes2 = try toSlice(testing.allocator, exec);
    defer testing.allocator.free(bytes2);
    const deser2 = try fromSlice(Command, arena.allocator(), bytes2);
    try testing.expectEqualStrings("SELECT 1", deser2.execute.query);
}

test "roundtrip union adjacent tagging" {
    const opts = @import("../../core/options.zig");
    const Msg = union(enum) {
        ping: void,
        data: i32,

        pub const serde = .{
            .tag = opts.UnionTag.adjacent,
            .tag_field = "t",
            .content_field = "c",
        };
    };

    const ping: Msg = .ping;
    const bytes1 = try toSlice(testing.allocator, ping);
    defer testing.allocator.free(bytes1);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const deser1 = try fromSlice(Msg, arena.allocator(), bytes1);
    try testing.expectEqual(Msg.ping, deser1);

    const data: Msg = .{ .data = 42 };
    const bytes2 = try toSlice(testing.allocator, data);
    defer testing.allocator.free(bytes2);
    const deser2 = try fromSlice(Msg, arena.allocator(), bytes2);
    try testing.expectEqual(Msg{ .data = 42 }, deser2);
}

test "roundtrip union untagged" {
    const opts = @import("../../core/options.zig");
    const Val = union(enum) {
        num: i32,
        str: []const u8,

        pub const serde = .{
            .tag = opts.UnionTag.untagged,
        };
    };

    const n: Val = .{ .num = 42 };
    const bytes1 = try toSlice(testing.allocator, n);
    defer testing.allocator.free(bytes1);
    const deser1 = try fromSlice(Val, testing.allocator, bytes1);
    try testing.expectEqual(Val{ .num = 42 }, deser1);

    const s: Val = .{ .str = "hello" };
    const bytes2 = try toSlice(testing.allocator, s);
    defer testing.allocator.free(bytes2);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const deser2 = try fromSlice(Val, arena.allocator(), bytes2);
    try testing.expectEqualStrings("hello", deser2.str);
}

test "roundtrip StringHashMap" {
    var map = compat.initMap(std.StringHashMap(i32), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, "a", 1);
    try compat.putMap(&map, testing.allocator, "b", 2);

    const bytes = try toSlice(testing.allocator, map);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var result = try fromSlice(std.StringHashMap(i32), arena.allocator(), bytes);
    try testing.expectEqual(@as(i32, 1), result.get("a").?);
    try testing.expectEqual(@as(i32, 2), result.get("b").?);
}

test "roundtrip integer-keyed map" {
    // Keys on both sides of each integer encoding boundary.
    const keys = [_]i64{ std.math.minInt(i64), -2147483649, -33, -32, -1, 0, 127, 128, 65536, std.math.maxInt(i64) };
    var map = compat.initMap(std.AutoHashMap(i64, i64), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    for (keys) |k| try compat.putMap(&map, testing.allocator, k, k);

    const bytes = try toSlice(testing.allocator, map);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var result = try fromSlice(std.AutoHashMap(i64, i64), arena.allocator(), bytes);
    try testing.expectEqual(@as(u32, keys.len), result.count());
    for (keys) |k| try testing.expectEqual(@as(?i64, k), result.get(k));
}

test "roundtrip map with u64 max key" {
    var map = compat.initMap(std.AutoHashMap(u64, u8), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, std.math.maxInt(u64), 1);

    const bytes = try toSlice(testing.allocator, map);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var result = try fromSlice(std.AutoHashMap(u64, u8), arena.allocator(), bytes);
    try testing.expectEqual(@as(?u8, 1), result.get(std.math.maxInt(u64)));
}

test "roundtrip struct with integer-keyed map field" {
    const Inventory = struct {
        name: []const u8,
        counts: std.AutoHashMap(u32, u32),
    };
    var counts = compat.initMap(std.AutoHashMap(u32, u32), testing.allocator);
    defer compat.deinitMap(&counts, testing.allocator);
    try compat.putMap(&counts, testing.allocator, 101, 3);
    try compat.putMap(&counts, testing.allocator, 202, 0);

    const bytes = try toSlice(testing.allocator, Inventory{ .name = "shelf", .counts = counts });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var result = try fromSlice(Inventory, arena.allocator(), bytes);
    try testing.expectEqualStrings("shelf", result.name);
    try testing.expectEqual(@as(u32, 2), result.counts.count());
    try testing.expectEqual(@as(?u32, 3), result.counts.get(101));
    try testing.expectEqual(@as(?u32, 0), result.counts.get(202));
}

test "roundtrip nested integer-keyed maps" {
    var inner = compat.initMap(std.AutoHashMap(i16, bool), testing.allocator);
    defer compat.deinitMap(&inner, testing.allocator);
    try compat.putMap(&inner, testing.allocator, -300, true);
    var outer = compat.initMap(std.AutoHashMap(u8, std.AutoHashMap(i16, bool)), testing.allocator);
    defer compat.deinitMap(&outer, testing.allocator);
    try compat.putMap(&outer, testing.allocator, 1, inner);

    const bytes = try toSlice(testing.allocator, outer);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var result = try fromSlice(std.AutoHashMap(u8, std.AutoHashMap(i16, bool)), arena.allocator(), bytes);
    try testing.expectEqual(@as(?bool, true), result.get(1).?.get(-300));
}

test "integer keys decode into StringHashMap as decimal text" {
    // {"a": 1, -9: 2, 300: 3}. Two integer keys check that each key is
    // copied out before the next one is decoded into the same buffer.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var result = try fromSlice(std.StringHashMap(i32), arena.allocator(), &.{ 0x83, 0xa1, 'a', 0x01, 0xf7, 0x02, 0xcd, 0x01, 0x2c, 0x03 });
    try testing.expectEqual(@as(u32, 3), result.count());
    try testing.expectEqual(@as(?i32, 1), result.get("a"));
    try testing.expectEqual(@as(?i32, 2), result.get("-9"));
    try testing.expectEqual(@as(?i32, 3), result.get("300"));
}

test "integer and string keys that normalize equally replace the previous value" {
    const Map = std.StringHashMap([]const u8);
    // {7: "a", "7": "b"}; release both the replaced value and its duplicate key.
    const result = try fromSlice(Map, testing.allocator, &.{ 0x82, 0x07, 0xa1, 'a', 0xa1, '7', 0xa1, 'b' });
    defer core_deserialize.freeAllocated(Map, result, testing.allocator);
    try testing.expectEqual(@as(u32, 1), result.count());
    try testing.expectEqualStrings("b", result.get("7").?);
}

test "integer map key matches a field renamed to its decimal text" {
    const Reading = struct {
        seven: u8,
        pub const serde = .{ .rename = .{ .seven = "7" } };
    };
    const result = try fromSlice(Reading, testing.allocator, &.{ 0x81, 0x07, 0x05 }); // {7: 5}
    try testing.expectEqual(@as(u8, 5), result.seven);
}

test "integer map key is an unknown struct field" {
    // {7: 1, "a": 2}
    const input = [_]u8{ 0x82, 0x07, 0x01, 0xa1, 'a', 0x02 };
    const Lenient = struct { a: u8 };
    const result = try fromSlice(Lenient, testing.allocator, &input);
    try testing.expectEqual(@as(u8, 2), result.a);

    const Strict = struct {
        a: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    try testing.expectError(error.UnknownField, fromSlice(Strict, testing.allocator, &input));
}

fn decodeIntegerKeyedMap(allocator: std.mem.Allocator, bytes: []const u8) !void {
    const map = try fromSlice(std.AutoHashMap(i32, []const u8), allocator, bytes);
    defer core_deserialize.freeAllocated(std.AutoHashMap(i32, []const u8), map, allocator);
    try testing.expectEqualStrings("minus nine", map.get(-9).?);
}

test "integer-keyed map decoding releases memory at every allocation failure" {
    var map = compat.initMap(std.AutoHashMap(i32, []const u8), testing.allocator);
    defer compat.deinitMap(&map, testing.allocator);
    try compat.putMap(&map, testing.allocator, -9, "minus nine");
    try compat.putMap(&map, testing.allocator, 7, "seven");
    try compat.putMap(&map, testing.allocator, 100000, "large");

    const bytes = try toSlice(testing.allocator, map);
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, decodeIntegerKeyedMap, .{bytes});
}

test "roundtrip tuple" {
    const Tuple = struct { i32, []const u8 };
    const bytes = try toSlice(testing.allocator, Tuple{ 42, "hello" });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try fromSlice(Tuple, arena.allocator(), bytes);
    try testing.expectEqual(@as(i32, 42), result[0]);
    try testing.expectEqualStrings("hello", result[1]);
}

test "roundtrip flatten" {
    const Metadata = struct {
        created_by: []const u8,
        version: i32 = 1,
    };
    const User = struct {
        name: []const u8,
        meta: Metadata,

        pub const serde = .{
            .flatten = &[_][]const u8{"meta"},
        };
    };

    const user: User = .{ .name = "Alice", .meta = .{ .created_by = "admin", .version = 2 } };
    const bytes = try toSlice(testing.allocator, user);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(User, arena.allocator(), bytes);
    try testing.expectEqualStrings("Alice", val.name);
    try testing.expectEqualStrings("admin", val.meta.created_by);
    try testing.expectEqual(@as(i32, 2), val.meta.version);
}

test "roundtrip with UnixTimestampMs" {
    const ts = @import("../../helpers/timestamp.zig");
    const Event = struct {
        name: []const u8,
        created_at: i64,

        pub const serde = .{
            .with = .{
                .created_at = ts.UnixTimestampMs,
            },
        };
    };

    const event: Event = .{ .name = "deploy", .created_at = 1700000 };
    const bytes = try toSlice(testing.allocator, event);
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(Event, arena.allocator(), bytes);
    try testing.expectEqualStrings("deploy", val.name);
    try testing.expectEqual(@as(i64, 1700000), val.created_at);
}

test "roundtrip enum integer repr" {
    const opts = @import("../../core/options.zig");
    const Status = enum(u8) {
        active = 0,
        inactive = 1,
        pending = 2,

        pub const serde = .{
            .enum_repr = opts.EnumRepr.integer,
        };
    };
    const status: Status = .inactive;
    const bytes = try toSlice(testing.allocator, status);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Status, testing.allocator, bytes);
    try testing.expectEqual(Status.inactive, val);
}

test "roundtrip pointer" {
    const val: i32 = 42;
    const ptr: *const i32 = &val;
    const bytes = try toSlice(testing.allocator, ptr);
    defer testing.allocator.free(bytes);

    const result = try fromSlice(*const i32, testing.allocator, bytes);
    defer testing.allocator.destroy(result);
    try testing.expectEqual(@as(i32, 42), result.*);
}

test "roundtrip custom zerdeSerialize/zerdeDeserialize" {
    const StringWrappedU64 = struct {
        inner: u64,

        pub fn zerdeSerialize(self: @This(), serializer: anytype) !void {
            var buf: [20]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{self.inner}) catch unreachable;
            try serializer.serializeString(s);
        }

        pub fn zerdeDeserialize(comptime _: type, allocator: std.mem.Allocator, deserializer: anytype) @TypeOf(deserializer.*).Error!@This() {
            const str = try deserializer.deserializeString(allocator);
            defer allocator.free(str);
            return .{ .inner = std.fmt.parseInt(u64, str, 10) catch return error.WrongType };
        }
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const original = StringWrappedU64{ .inner = 12345 };
    const bytes = try toSlice(testing.allocator, original);
    defer testing.allocator.free(bytes);
    const result = try fromSlice(StringWrappedU64, arena.allocator(), bytes);
    try testing.expectEqual(@as(u64, 12345), result.inner);
}

test "deny_unknown_fields" {
    const Strict = struct {
        x: i32,
        pub const serde = .{
            .deny_unknown_fields = true,
        };
    };
    const bytes = try toSlice(testing.allocator, Strict{ .x = 10 });
    defer testing.allocator.free(bytes);
    const val = try fromSlice(Strict, testing.allocator, bytes);
    try testing.expectEqual(@as(i32, 10), val.x);
}

test "skip nested unknown field" {
    const Document = struct { id: u8 };
    const bytes = [_]u8{
        0x82,
        0xa2,
        'i',
        'd',
        1,
        0xa5,
        'e',
        'x',
        't',
        'r',
        'a',
        0x91,
        0x81,
        0xa1,
        'x',
        0x92,
        2,
        3,
    };
    const value = try fromSlice(Document, testing.allocator, &bytes);
    try testing.expectEqual(@as(u8, 1), value.id);
}

test "serialize skip if null" {
    const serde_opts = @import("../../core/options.zig");
    const Partial = struct {
        name: []const u8,
        email: ?[]const u8,

        pub const serde = .{
            .skip = .{ .email = serde_opts.SkipMode.null },
        };
    };

    const bytes1 = try toSlice(testing.allocator, Partial{ .name = "Alice", .email = null });
    defer testing.allocator.free(bytes1);
    const bytes2 = try toSlice(testing.allocator, Partial{ .name = "Alice", .email = "a@b.c" });
    defer testing.allocator.free(bytes2);

    // Verify the non-null version is longer (contains the email field).
    try testing.expect(bytes2.len > bytes1.len);
}

test "skip null map count" {
    const serde_opts = @import("../../core/options.zig");
    const Partial = struct {
        name: []const u8,
        email: ?[]const u8,

        pub const serde = .{
            .skip = .{ .email = serde_opts.SkipMode.null },
        };
    };

    const bytes = try toSlice(testing.allocator, Partial{ .name = "alice", .email = null });
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0xa4, 'n', 'a', 'm', 'e', 0xa5, 'a', 'l', 'i', 'c', 'e' }, bytes);
}

test "serialize skip if empty" {
    const serde_opts = @import("../../core/options.zig");
    const Tagged = struct {
        id: i32,
        tags: []const []const u8,

        pub const serde = .{
            .skip = .{ .tags = serde_opts.SkipMode.empty },
        };
    };

    const bytes1 = try toSlice(testing.allocator, Tagged{ .id = 1, .tags = &.{} });
    defer testing.allocator.free(bytes1);
    const tags: []const []const u8 = &.{"a"};
    const bytes2 = try toSlice(testing.allocator, Tagged{ .id = 1, .tags = tags });
    defer testing.allocator.free(bytes2);
    try testing.expect(bytes2.len > bytes1.len);
}

test "roundtrip unicode string" {
    const emoji: []const u8 = "hello 🌍";
    const bytes = try toSlice(testing.allocator, emoji);
    defer testing.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice([]const u8, arena.allocator(), bytes);
    try testing.expectEqualStrings(emoji, val);
}

test "struct with combined serde options" {
    const serde_opts = @import("../../core/options.zig");
    const Record = struct {
        record_id: u64,
        display_name: []const u8,
        secret_key: []const u8 = "",
        opt_note: ?[]const u8,
        retry_count: i32 = 5,

        pub const serde = .{
            .rename = .{ .record_id = "id" },
            .rename_all = serde_opts.NamingConvention.camel_case,
            .skip = .{
                .secret_key = serde_opts.SkipMode.always,
                .opt_note = serde_opts.SkipMode.null,
            },
        };
    };

    const bytes = try toSlice(testing.allocator, Record{
        .record_id = 42,
        .display_name = "test",
        .secret_key = "s3cret",
        .opt_note = null,
        .retry_count = 3,
    });
    defer testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try fromSlice(Record, arena.allocator(), bytes);
    try testing.expectEqual(@as(u64, 42), val.record_id);
    try testing.expectEqualStrings("test", val.display_name);
    try testing.expectEqual(@as(i32, 3), val.retry_count);
    try testing.expectEqual(@as(?[]const u8, null), val.opt_note);
}

test "roundtrip i128 within i64 range" {
    const v: i128 = 123456;
    const bytes = try toSlice(testing.allocator, v);
    defer testing.allocator.free(bytes);
    const val = try fromSlice(i128, testing.allocator, bytes);
    try testing.expectEqual(v, val);
}

test "deserialize error: truncated input" {
    const result = fromSlice(i32, testing.allocator, &.{ 0xce, 0x12 });
    try testing.expectError(error.UnexpectedEof, result);
}

test "deserialize error: oversized array length" {
    const input = [_]u8{ 0xdd, 0xff, 0xff, 0xff, 0xff, 0x01 };
    const result = fromSlice([]const i32, testing.allocator, &input);
    try testing.expectError(error.UnexpectedEof, result);
}

test "deserialize error: oversized map length" {
    const Partial = struct { a: i32 };
    const input = [_]u8{ 0xdf, 0xff, 0xff, 0xff, 0xff };
    const result = fromSlice(Partial, testing.allocator, &input);
    try testing.expectError(error.UnexpectedEof, result);
}

test "deserialize error: missing required field" {
    // Encode a map with only one key, deserialize into struct with two required fields.
    const Partial = struct { a: i32 };
    const bytes = try toSlice(testing.allocator, Partial{ .a = 1 });
    defer testing.allocator.free(bytes);

    const Full = struct { a: i32, b: i32 };
    const result = fromSlice(Full, testing.allocator, bytes);
    try testing.expectError(error.MissingField, result);
}

test "deserialize error: type mismatch" {
    // Encode a bool, try to deserialize as struct.
    const bytes = try toSlice(testing.allocator, true);
    defer testing.allocator.free(bytes);
    const Point = struct { x: i32 };
    const result = fromSlice(Point, testing.allocator, bytes);
    try testing.expectError(error.WrongType, result);
}

test "skip unknown extensions before known fields" {
    const Document = struct { id: u8 };
    // Opaque payloads may contain otherwise invalid MessagePack tags.
    // Timestamp encodings cover seconds-only, seconds+nanos, and signed seconds.
    const fixtures = .{
        [_]u8{ 0xc7, 0, 1 },
        [_]u8{ 0xc7, 2, 1, 0xc1, 0xc1 },
        [_]u8{ 0xc8, 0, 2, 1, 0xc1, 0xc1 },
        [_]u8{ 0xc9, 0, 0, 0, 2, 1, 0xc1, 0xc1 },
        [_]u8{ 0xd4, 1, 0xc1 },
        [_]u8{ 0xd5, 1, 0xc1, 0xc1 },
        [_]u8{ 0xd6, 0xff, 0, 0, 0, 42 },
        [_]u8{ 0xd7, 0xff, 0, 0, 0, 0, 0, 0, 0, 42 },
        [_]u8{ 0xc7, 12, 0xff, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff },
        [_]u8{ 0xd8, 1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1 },
    };
    inline for (fixtures) |extension| {
        const prefix = [_]u8{ 0x82, 0xa2, 't', 's' };
        const suffix = [_]u8{ 0xa2, 'i', 'd', 7 };
        const direct = prefix ++ extension ++ suffix;
        const nested = prefix ++ [_]u8{ 0x91, 0x81, 0xa1, 'x' } ++ extension ++ suffix;
        try testing.expectEqual(@as(u8, 7), (try fromSlice(Document, testing.allocator, &direct)).id);
        try testing.expectEqual(@as(u8, 7), (try fromSlice(Document, testing.allocator, &nested)).id);
    }

    const Strict = struct {
        id: u8,
        pub const serde = .{ .deny_unknown_fields = true };
    };
    const bytes = [_]u8{ 0x82, 0xa2, 't', 's', 0xd6, 0xff, 0, 0, 0, 42, 0xa2, 'i', 'd', 7 };
    try testing.expectError(error.UnknownField, fromSlice(Strict, testing.allocator, &bytes));

    // Skipping extensions is not the same as deserializing them as a typed value.
    try testing.expectError(error.WrongType, fromSlice(u8, testing.allocator, &.{ 0xd4, 1, 0 }));
}

test "impossible sized arrays and maps fail before allocation" {
    var backing: [128]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    const array_inputs = [_][]const u8{
        &.{0x91},
        &.{ 0xdc, 0x40, 0x00 },
        &.{ 0xdd, 0x00, 0x01, 0x00, 0x00 },
        &.{ 0xdd, 0xff, 0xff, 0xff, 0xff, 0x01 },
    };
    for (array_inputs) |input| {
        try testing.expectError(error.UnexpectedEof, fromSlice([]u32, fixed.allocator(), input));
    }
    const Record = struct { a: u32 };
    const map_inputs = [_][]const u8{
        &.{ 0x81, 0xa0 },
        &.{ 0xde, 0x00, 0x01 },
        &.{ 0xdf, 0xff, 0xff, 0xff, 0xff },
    };
    for (map_inputs) |input| {
        try testing.expectError(error.UnexpectedEof, fromSlice(Record, fixed.allocator(), input));
    }
    // Minimum legal one-byte elements and key/value tags remain valid.
    const ints = try fromSlice([]u32, testing.allocator, &.{ 0x92, 0, 1 });
    defer testing.allocator.free(ints);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, ints);
    try testing.expectEqual(@as(u32, 1), (try fromSlice(Record, testing.allocator, &.{ 0x81, 0xa1, 'a', 1 })).a);
}

test "typed recursive map depth default and explicit override" {
    const Node = struct { name: []const u8, next: ?*@This() };
    const prefix = [_]u8{ 0x82, 0xa4, 'n', 'a', 'm', 'e', 0xa1, 'x', 0xa4, 'n', 'e', 'x', 't' };
    const depth = 300;
    const input = try testing.allocator.alloc(u8, prefix.len * depth + 1);
    defer testing.allocator.free(input);
    for (0..depth) |i| @memcpy(input[i * prefix.len ..][0..prefix.len], &prefix);
    input[input.len - 1] = 0xc0;

    // Include allocated sibling fields before the recursive branch; the test
    // allocator detects missing cleanup when the depth limit unwinds.
    try testing.expectError(error.MaxDepthExceeded, fromSlice(Node, testing.allocator, input));

    const boundary = try testing.allocator.dupe(u8, input[0 .. prefix.len * 256 + 1]);
    defer testing.allocator.free(boundary);
    boundary[boundary.len - 1] = 0xc0;
    const valid = try fromSlice(Node, testing.allocator, boundary);
    defer core_deserialize.freeAllocated(Node, valid, testing.allocator);

    var root = try fromSliceWith(Node, testing.allocator, input, .{ .max_depth = 300 });
    defer core_deserialize.freeAllocated(Node, root, testing.allocator);
    var count: usize = 1;
    var node = &root;
    while (node.next) |next| {
        try testing.expectEqualStrings("x", node.name);
        count += 1;
        node = next;
    }
    try testing.expectEqual(@as(usize, depth), count);
    try testing.expectError(error.MaxDepthExceeded, fromSliceWith(Node, testing.allocator, input, .{ .max_depth = 299 }));
}

test "typed arrays and sibling containers honor nesting depth" {
    const Tree = struct { c: []const @This() };
    // Two maps and two arrays, including terminal empty array.
    const wire = [_]u8{ 0x81, 0xa1, 'c', 0x91, 0x81, 0xa1, 'c', 0x90 };
    try testing.expectError(error.MaxDepthExceeded, fromSliceWith(Tree, testing.allocator, &wire, .{ .max_depth = 3 }));
    const good = try fromSliceWith(Tree, testing.allocator, &wire, .{ .max_depth = 4 });
    defer core_deserialize.freeAllocated(Tree, good, testing.allocator);
    try testing.expectEqual(@as(usize, 1), good.c.len);
    try testing.expectEqual(@as(usize, 0), good.c[0].c.len);

    const siblings = [_]u8{ 0x92, 0x91, 1, 0x91, 2 };
    const arr = try fromSliceWith([][]u32, testing.allocator, &siblings, .{ .max_depth = 2 });
    defer core_deserialize.freeAllocated([][]u32, arr, testing.allocator);
    try testing.expectEqual(@as(u32, 2), arr[1][0]);
    try testing.expectEqual(@as(u32, 1), try fromSliceWith(u32, testing.allocator, &.{1}, .{ .max_depth = 0 }));
    try testing.expectError(error.MaxDepthExceeded, fromSliceWith([]u32, testing.allocator, &.{0x90}, .{ .max_depth = 0 }));
}

test "typed external and untagged union depth errors propagate" {
    const Node = union(enum) { next: *@This(), done: void };
    const wire = [_]u8{ 0x81, 0xa4, 'n', 'e', 'x', 't', 0x81, 0xa4, 'n', 'e', 'x', 't', 0xa4, 'd', 'o', 'n', 'e' };
    try testing.expectError(error.MaxDepthExceeded, fromSliceWith(Node, testing.allocator, &wire, .{ .max_depth = 1 }));
    const good = try fromSliceWith(Node, testing.allocator, &wire, .{ .max_depth = 2 });
    defer core_deserialize.freeAllocated(Node, good, testing.allocator);

    const Untagged = union(enum) {
        branch: Branch,
        fallback: struct {},
        const Parent = @This();
        const Branch = struct { next: ?*Parent };
        pub const serde = .{ .tag = @import("../../core/options.zig").UnionTag.untagged };
    };
    const nested = [_]u8{ 0x81, 0xa4, 'n', 'e', 'x', 't', 0x81, 0xa4, 'n', 'e', 'x', 't', 0xc0 };
    // The fallback could otherwise silently skip the recursive field.
    try testing.expectError(error.MaxDepthExceeded, fromSliceWith(Untagged, testing.allocator, &nested, .{ .max_depth = 1 }));
    const parsed = try fromSliceWith(Untagged, testing.allocator, &nested, .{ .max_depth = 2 });
    defer core_deserialize.freeAllocated(Untagged, parsed, testing.allocator);
    try testing.expect(parsed == .branch);
}

test "unknown nested values remain iteratively skippable" {
    // Limit typed traversal to the outer map, not the skipped unknown array.
    const Record = struct { id: u8 };
    const wire = [_]u8{ 0x82, 0xa1, 'x', 0x91, 0x91, 0x91, 0, 0xa2, 'i', 'd', 7 };
    const parsed = try fromSliceWithSchema(Record, testing.allocator, &wire, .{ .max_depth = 1 }, {});
    try testing.expectEqual(@as(u8, 7), parsed.id);
}

test "internal and adjacent union replay obeys typed depth" {
    const opts = @import("../../core/options.zig");
    const Internal = union(enum) {
        branch: Branch,
        done: void,
        const Parent = @This();
        const Branch = struct { next: ?*Parent };
        pub const serde = .{ .tag = opts.UnionTag.internal, .tag_field = "t" };
    };
    const internal_wire = [_]u8{ 0x82, 0xa1, 't', 0xa6, 'b', 'r', 'a', 'n', 'c', 'h', 0xa4, 'n', 'e', 'x', 't', 0x81, 0xa1, 't', 0xa4, 'd', 'o', 'n', 'e' };
    try testing.expectError(error.MaxDepthExceeded, fromSliceWith(Internal, testing.allocator, &internal_wire, .{ .max_depth = 1 }));
    const i = try fromSliceWith(Internal, testing.allocator, &internal_wire, .{ .max_depth = 2 });
    defer core_deserialize.freeAllocated(Internal, i, testing.allocator);
    try testing.expect(i == .branch);
    try testing.expect(i.branch.next.?.* == .done);

    const Adjacent = union(enum) {
        next: *@This(),
        done: void,
        pub const serde = .{ .tag = opts.UnionTag.adjacent, .tag_field = "t", .content_field = "c" };
    };
    const adjacent_wire = [_]u8{ 0x82, 0xa1, 't', 0xa4, 'n', 'e', 'x', 't', 0xa1, 'c', 0x81, 0xa1, 't', 0xa4, 'd', 'o', 'n', 'e' };
    try testing.expectError(error.MaxDepthExceeded, fromSliceWith(Adjacent, testing.allocator, &adjacent_wire, .{ .max_depth = 1 }));
    const a = try fromSliceWith(Adjacent, testing.allocator, &adjacent_wire, .{ .max_depth = 2 });
    defer core_deserialize.freeAllocated(Adjacent, a, testing.allocator);
    try testing.expect(a == .next);
    try testing.expect(a.next.* == .done);
}

fn decodeRecursiveAllocationPaths(allocator: std.mem.Allocator) !void {
    const Node = struct { name: []const u8, next: ?*@This() };
    const prefix = [_]u8{ 0x82, 0xa4, 'n', 'a', 'm', 'e', 0xa1, 'x', 0xa4, 'n', 'e', 'x', 't' };
    const wire = prefix ++ prefix ++ [_]u8{0xc0};

    const good = try fromSliceWith(Node, allocator, &wire, .{ .max_depth = 2 });
    defer core_deserialize.freeAllocated(Node, good, allocator);
    if (fromSliceWith(Node, allocator, &wire, .{ .max_depth = 1 })) |unexpected| {
        core_deserialize.freeAllocated(Node, unexpected, allocator);
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.MaxDepthExceeded => {},
        else => return err,
    }
}

test "depth error and recursive result survive allocation failure injection" {
    try testing.checkAllAllocationFailures(testing.allocator, decodeRecursiveAllocationPaths, .{});
}
