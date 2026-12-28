const std = @import("std");
const compat = @import("compat");
const core_deserialize = @import("../../core/deserialize.zig");
const reflect = @import("../../reflect.zig");

const Allocator = std.mem.Allocator;

pub const DeserializeError = error{
    OutOfMemory,
    UnexpectedTag,
    UnexpectedEof,
    UnknownField,
    MissingField,
    DuplicateField,
    Overflow,
    WrongType,
    TrailingData,
    WithFailed,
    MaxDepthExceeded,
};

pub const Options = struct {
    /// Maximum nesting of typed maps and arrays, including tagged-union maps.
    /// Unknown values are skipped iteratively without recursive stack use.
    /// Lower the limit for small stacks or types with large stack frames.
    /// Raise it only for trusted input and adequate stack space.
    max_depth: usize = 256,
};

pub const Deserializer = struct {
    pub const serde_protocol = struct {
        pub fn borrowedInput(_: *const Deserializer) ?[]const u8 {
            return null;
        }
        pub fn checkpoint(self: *const Deserializer) Deserializer {
            return self.*;
        }
        pub fn restore(self: *Deserializer, saved: Deserializer) void {
            self.* = saved;
        }
        pub fn fatalReplayError(_: *Deserializer, err: anyerror) bool {
            return err == error.MaxDepthExceeded;
        }
    };

    input: []const u8,
    pos: usize = 0,
    options: Options = .{},
    depth: usize = 0,

    pub const Error = DeserializeError;

    pub fn init(input: []const u8) Deserializer {
        return initWith(input, .{});
    }

    pub fn initWith(input: []const u8, options: Options) Deserializer {
        return .{ .input = input, .options = options };
    }

    fn checkDepth(self: *const Deserializer) Error!void {
        if (self.depth >= self.options.max_depth) return error.MaxDepthExceeded;
    }

    // Only the recursive descent needs to hold depth. A map/seq access can
    // finish early or return an error without leaving the parent one deeper.
    fn nested(self: *Deserializer, comptime T: type, allocator: Allocator) Error!T {
        self.depth += 1;
        defer self.depth -= 1;
        return core_deserialize.deserialize(T, allocator, self, .{});
    }

    pub fn deserializeBool(self: *Deserializer) Error!bool {
        const tag = try self.readByte();
        return switch (tag) {
            0xc2 => false,
            0xc3 => true,
            else => error.WrongType,
        };
    }

    pub fn deserializeInt(self: *Deserializer, comptime T: type) Error!T {
        const tag = try self.readByte();

        // For unsigned targets, read via u64 to avoid i64 overflow on large values.
        if (@typeInfo(T).int.signedness == .unsigned) {
            const val = try readUintValue(self, tag);
            return std.math.cast(T, val) orelse error.Overflow;
        }

        const val = try readIntValue(self, tag);
        return std.math.cast(T, val) orelse error.Overflow;
    }

    pub fn deserializeFloat(self: *Deserializer, comptime T: type) Error!T {
        const tag = try self.readByte();
        return switch (tag) {
            0xca => {
                const bits = try self.readBE(u32);
                const f: f32 = @bitCast(bits);
                return @floatCast(f);
            },
            0xcb => {
                const bits = try self.readBE(u64);
                const f: f64 = @bitCast(bits);
                return @floatCast(f);
            },
            // Allow integers to be read as float.
            else => {
                const ival = readIntValue(self, tag) catch return error.WrongType;
                return @floatFromInt(ival);
            },
        };
    }

    pub fn deserializeString(self: *Deserializer, allocator: Allocator) Error![]const u8 {
        const tag = try self.readByte();
        const len = try readStrLen(tag, self);
        const raw = try self.readSlice(len);
        const copy = allocator.alloc(u8, len) catch return error.OutOfMemory;
        @memcpy(copy, raw);
        return copy;
    }

    pub fn deserializeBytes(self: *Deserializer, allocator: Allocator) Error![]u8 {
        const tag = try self.readByte();
        const len = readBinLen(tag, self) catch return error.WrongType;
        const raw = try self.readSlice(len);
        const copy = allocator.alloc(u8, len) catch return error.OutOfMemory;
        @memcpy(copy, raw);
        return copy;
    }

    pub fn deserializeVoid(self: *Deserializer) Error!void {
        const tag = try self.readByte();
        if (tag != 0xc0) return error.WrongType;
    }

    pub fn deserializeOptional(self: *Deserializer, comptime T: type, allocator: Allocator) Error!?T {
        if (self.pos >= self.input.len) return error.UnexpectedEof;
        if (self.input[self.pos] == 0xc0) {
            self.pos += 1;
            return null;
        }
        return try core_deserialize.deserialize(T, allocator, self, .{});
    }

    pub fn deserializeEnum(self: *Deserializer, comptime T: type) Error!T {
        const tag = try self.readByte();
        const len = readStrLen(tag, self) catch return error.WrongType;
        const raw = try self.readSlice(len);
        inline for (reflect.enumFields(T)) |field| {
            if (std.mem.eql(u8, raw, field.name))
                return @enumFromInt(field.value);
        }
        return error.UnexpectedTag;
    }

    pub fn deserializeUnion(self: *Deserializer, comptime T: type, allocator: Allocator) Error!T {
        const fields = reflect.unionFields(T);

        // Void variants may be encoded as bare strings.
        if (self.pos < self.input.len) {
            const peek_tag = self.input[self.pos];
            if (isStrTag(peek_tag)) {
                const saved = self.pos;
                self.pos += 1;
                const len = readStrLen(peek_tag, self) catch {
                    self.pos = saved;
                    return error.WrongType;
                };
                const name = self.readSlice(len) catch {
                    self.pos = saved;
                    return error.WrongType;
                };
                inline for (fields) |field| {
                    if (field.type == void and std.mem.eql(u8, name, field.name)) {
                        return @unionInit(T, field.name, {});
                    }
                }
                self.pos = saved;
            }
        }

        // External tagging: map(1) { variant_name: payload }
        const map_tag = try self.readByte();
        const map_len = readMapLen(map_tag, self) catch return error.WrongType;
        if (map_len != 1) return error.WrongType;
        try self.checkDepth();
        if (map_len > (self.input.len - self.pos) / 2) return error.UnexpectedEof;

        const key_tag = try self.readByte();
        const key_len = readStrLen(key_tag, self) catch return error.WrongType;
        const variant_name = try self.readSlice(key_len);

        inline for (fields) |field| {
            if (std.mem.eql(u8, variant_name, field.name)) {
                if (field.type == void) {
                    const nil_tag = try self.readByte();
                    if (nil_tag != 0xc0) return error.WrongType;
                    return @unionInit(T, field.name, {});
                } else {
                    const payload = try self.nested(field.type, allocator);
                    return @unionInit(T, field.name, payload);
                }
            }
        }
        return error.UnexpectedTag;
    }

    pub fn deserializeStruct(self: *Deserializer, comptime _: type) Error!MapAccess {
        const tag = try self.readByte();
        const len = readMapLen(tag, self) catch return error.WrongType;
        try self.checkDepth();
        // Every key and value consumes at least one byte.
        if (len > (self.input.len - self.pos) / 2) return error.UnexpectedEof;
        return .{ .parent = self, .remaining = len };
    }

    pub fn deserializeSeq(self: *Deserializer, comptime T: type, allocator: Allocator) Error!T {
        const info = @typeInfo(T);
        if (info != .pointer or info.pointer.size != .slice)
            @compileError("deserializeSeq expects a slice type");
        const Child = info.pointer.child;

        const tag = try self.readByte();
        const len = readArrayLen(tag, self) catch return error.WrongType;
        try self.checkDepth();

        if (len > self.input.len - self.pos) return error.UnexpectedEof;
        const items = allocator.alloc(Child, len) catch return error.OutOfMemory;
        var initialized: usize = 0;
        errdefer {
            for (items[0..initialized]) |elem| {
                core_deserialize.freeAllocated(Child, elem, allocator);
            }
            allocator.free(items);
        }

        for (items) |*item| {
            item.* = try self.nested(Child, allocator);
            initialized += 1;
        }

        return items;
    }

    pub fn deserializeSeqAccess(self: *Deserializer) Error!SeqAccess {
        const tag = try self.readByte();
        const len = readArrayLen(tag, self) catch return error.WrongType;
        try self.checkDepth();
        // Reject impossible hints before the generic core reserves a slice.
        if (len > self.input.len - self.pos) return error.UnexpectedEof;
        return .{ .parent = self, .remaining = len };
    }

    pub fn raiseError(_: *Deserializer, err: anyerror) Error {
        return errorFromAny(err);
    }

    // Raw read helpers.

    fn readByte(self: *Deserializer) Error!u8 {
        if (self.pos >= self.input.len) return error.UnexpectedEof;
        const b = self.input[self.pos];
        self.pos += 1;
        return b;
    }

    fn readSlice(self: *Deserializer, len: usize) Error![]const u8 {
        if (len > self.input.len - self.pos) return error.UnexpectedEof;
        const s = self.input[self.pos..][0..len];
        self.pos += len;
        return s;
    }

    fn readBE(self: *Deserializer, comptime T: type) Error!T {
        const bytes = try self.readSlice(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
    }

    fn skipValue(self: *Deserializer) Error!void {
        const tag = try self.readByte();
        try skipByTag(self, tag);
    }
};

pub const MapAccess = struct {
    pub const serde_protocol = struct {
        pub fn borrowedInput(self: *const MapAccess) ?[]const u8 {
            return Deserializer.serde_protocol.borrowedInput(self.parent);
        }
    };

    parent: *Deserializer,
    remaining: usize,
    /// Decimal text of the current integer key; valid until the next `nextKey`.
    /// 20 bytes hold any u64 or i64.
    key_buffer: [20]u8 = undefined,

    pub const Error = DeserializeError;

    pub fn nextKey(self: *MapAccess, _: Allocator) Error!?[]const u8 {
        if (self.remaining == 0) return null;
        const tag = try self.parent.readByte();
        // The core reads map keys as text and parses integer keys back, so
        // integer keys are handed over as decimal text, as ETF does.
        if (isUintTag(tag)) {
            const value = try readUintValue(self.parent, tag);
            return std.fmt.bufPrint(&self.key_buffer, "{d}", .{value}) catch return error.Overflow;
        }
        if (isSintTag(tag)) {
            const value = try readIntValue(self.parent, tag);
            return std.fmt.bufPrint(&self.key_buffer, "{d}", .{value}) catch return error.Overflow;
        }
        const len = readStrLen(tag, self.parent) catch return error.WrongType;
        return try self.parent.readSlice(len);
    }

    pub fn nextValue(self: *MapAccess, comptime T: type, allocator: Allocator) Error!T {
        self.remaining -= 1;
        return self.parent.nested(T, allocator);
    }

    pub fn skipValue(self: *MapAccess) Error!void {
        self.remaining -= 1;
        try self.parent.skipValue();
    }

    pub fn raiseError(_: *MapAccess, err: anyerror) Error {
        return errorFromAny(err);
    }
};

pub const SeqAccess = struct {
    pub const serde_protocol = struct {
        pub fn borrowedInput(self: *const SeqAccess) ?[]const u8 {
            return Deserializer.serde_protocol.borrowedInput(self.parent);
        }
        pub fn sizeHint(self: *const SeqAccess) ?usize {
            return self.remaining;
        }
    };

    parent: *Deserializer,
    remaining: usize,

    pub const Error = DeserializeError;

    pub fn nextElement(self: *SeqAccess, comptime T: type, allocator: Allocator) Error!?T {
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const val = try self.parent.nested(T, allocator);
        return val;
    }
};

// Tag classification and reading helpers.

fn isStrTag(tag: u8) bool {
    return (tag & 0xe0 == 0xa0) or tag == 0xd9 or tag == 0xda or tag == 0xdb;
}

/// Positive fixint and uint 8/16/32/64.
fn isUintTag(tag: u8) bool {
    return tag <= 0x7f or (tag >= 0xcc and tag <= 0xcf);
}

/// Negative fixint and int 8/16/32/64.
fn isSintTag(tag: u8) bool {
    return tag >= 0xe0 or (tag >= 0xd0 and tag <= 0xd3);
}

fn readStrLen(tag: u8, d: *Deserializer) DeserializeError!usize {
    if (tag & 0xe0 == 0xa0) return @as(usize, tag & 0x1f);
    return switch (tag) {
        0xd9 => @as(usize, try d.readByte()),
        0xda => @as(usize, try d.readBE(u16)),
        0xdb => @as(usize, try d.readBE(u32)),
        else => error.WrongType,
    };
}

fn readBinLen(tag: u8, d: *Deserializer) DeserializeError!usize {
    return switch (tag) {
        0xc4 => @as(usize, try d.readByte()),
        0xc5 => @as(usize, try d.readBE(u16)),
        0xc6 => @as(usize, try d.readBE(u32)),
        else => error.WrongType,
    };
}

fn readMapLen(tag: u8, d: *Deserializer) DeserializeError!usize {
    if (tag & 0xf0 == 0x80) return @as(usize, tag & 0x0f);
    return switch (tag) {
        0xde => @as(usize, try d.readBE(u16)),
        0xdf => @as(usize, try d.readBE(u32)),
        else => error.WrongType,
    };
}

fn readArrayLen(tag: u8, d: *Deserializer) DeserializeError!usize {
    if (tag & 0xf0 == 0x90) return @as(usize, tag & 0x0f);
    return switch (tag) {
        0xdc => @as(usize, try d.readBE(u16)),
        0xdd => @as(usize, try d.readBE(u32)),
        else => error.WrongType,
    };
}

// Decode an unsigned integer from a tag byte. Returns u64 to avoid truncation.
fn readUintValue(d: *Deserializer, tag: u8) DeserializeError!u64 {
    if (tag <= 0x7f) return @intCast(tag);

    // Negative fixint -> cannot represent as unsigned
    if (tag >= 0xe0) return error.Overflow;

    return switch (tag) {
        0xcc => @as(u64, try d.readByte()),
        0xcd => @as(u64, try d.readBE(u16)),
        0xce => @as(u64, try d.readBE(u32)),
        0xcf => try d.readBE(u64),
        0xd0 => {
            const v: i8 = @bitCast(try d.readByte());
            return if (v >= 0) @intCast(v) else error.Overflow;
        },
        0xd1 => {
            const v: i16 = @bitCast(try d.readBE(u16));
            return if (v >= 0) @intCast(v) else error.Overflow;
        },
        0xd2 => {
            const v: i32 = @bitCast(try d.readBE(u32));
            return if (v >= 0) @intCast(v) else error.Overflow;
        },
        0xd3 => {
            const v: i64 = @bitCast(try d.readBE(u64));
            return if (v >= 0) @intCast(v) else error.Overflow;
        },
        else => error.WrongType,
    };
}

// Decode a signed integer from a tag byte. Returns i64.
fn readIntValue(d: *Deserializer, tag: u8) DeserializeError!i64 {
    // Positive fixint: 0x00–0x7f
    if (tag <= 0x7f) return @intCast(tag);

    // Negative fixint: 0xe0–0xff -> -32..-1
    if (tag >= 0xe0) return @as(i64, @as(i8, @bitCast(tag)));

    return switch (tag) {
        0xcc => @as(i64, try d.readByte()),
        0xcd => @as(i64, try d.readBE(u16)),
        0xce => @as(i64, try d.readBE(u32)),
        0xcf => blk: {
            const v = try d.readBE(u64);
            break :blk std.math.cast(i64, v) orelse return error.Overflow;
        },
        0xd0 => @as(i64, @as(i8, @bitCast(try d.readByte()))),
        0xd1 => @as(i64, @as(i16, @bitCast(try d.readBE(u16)))),
        0xd2 => @as(i64, @as(i32, @bitCast(try d.readBE(u32)))),
        0xd3 => @as(i64, @bitCast(try d.readBE(u64))),
        else => error.WrongType,
    };
}

// Skip a single msgpack value by tag. Containers add their children to a
// pending count instead of recursing, keeping deeply nested unknown values off
// the call stack.
// An extension carries a signed type byte followed by exactly len opaque bytes.
// Read separately to avoid computing len + 1 for an ext32 length on 32-bit targets.
fn skipExtension(d: *Deserializer, len: usize) DeserializeError!void {
    _ = try d.readByte();
    _ = try d.readSlice(len);
}

fn skipByTag(d: *Deserializer, first_tag: u8) DeserializeError!void {
    var remaining: usize = 1;
    var tag = first_tag;
    while (remaining > 0) {
        remaining -= 1;

        if (tag == 0xc0 or tag == 0xc2 or tag == 0xc3 or tag <= 0x7f or tag >= 0xe0) {
            // nil, bool, positive fixint, negative fixint
        } else switch (tag) {
            0xcc, 0xd0 => _ = try d.readSlice(1),
            0xcd, 0xd1 => _ = try d.readSlice(2),
            0xce, 0xd2, 0xca => _ = try d.readSlice(4),
            0xcf, 0xd3, 0xcb => _ = try d.readSlice(8),
            0xc4 => _ = try d.readSlice(try d.readByte()),
            0xc5 => _ = try d.readSlice(try d.readBE(u16)),
            0xc6 => _ = try d.readSlice(try d.readBE(u32)),
            0xc7 => try skipExtension(d, try d.readByte()),
            0xc8 => try skipExtension(d, try d.readBE(u16)),
            0xc9 => try skipExtension(d, try d.readBE(u32)),
            0xd4 => try skipExtension(d, 1),
            0xd5 => try skipExtension(d, 2),
            0xd6 => try skipExtension(d, 4),
            0xd7 => try skipExtension(d, 8),
            0xd8 => try skipExtension(d, 16),
            0xd9, 0xda, 0xdb => _ = try d.readSlice(try readStrLen(tag, d)),
            0xdc, 0xdd => remaining +|= try readArrayLen(tag, d),
            0xde, 0xdf => {
                const len = try readMapLen(tag, d);
                remaining +|= len;
                remaining +|= len;
            },
            else => {
                if (tag & 0xe0 == 0xa0) {
                    _ = try d.readSlice(tag & 0x1f);
                } else if (tag & 0xf0 == 0x90) {
                    remaining +|= tag & 0x0f;
                } else if (tag & 0xf0 == 0x80) {
                    const len: usize = tag & 0x0f;
                    remaining +|= len;
                    remaining +|= len;
                } else return error.UnexpectedTag;
            },
        }

        if (remaining > 0) tag = try d.readByte();
    }
}

fn errorFromAny(err: anyerror) DeserializeError {
    return switch (err) {
        error.UnknownField => error.UnknownField,
        error.MissingField => error.MissingField,
        error.DuplicateField => error.DuplicateField,
        error.UnexpectedEof => error.UnexpectedEof,
        error.OutOfMemory => error.OutOfMemory,
        error.WithFailed => error.WithFailed,
        error.MaxDepthExceeded => error.MaxDepthExceeded,
        else => error.WrongType,
    };
}

// Tests.

const testing = std.testing;

test "deserialize bool" {
    var d = Deserializer.init(&.{0xc3});
    try testing.expectEqual(true, try d.deserializeBool());

    var d2 = Deserializer.init(&.{0xc2});
    try testing.expectEqual(false, try d2.deserializeBool());
}

test "deserialize positive fixint" {
    var d = Deserializer.init(&.{42});
    try testing.expectEqual(@as(u8, 42), try d.deserializeInt(u8));
}

test "deserialize uint8" {
    var d = Deserializer.init(&.{ 0xcc, 200 });
    try testing.expectEqual(@as(u8, 200), try d.deserializeInt(u8));
}

test "deserialize uint16" {
    var d = Deserializer.init(&.{ 0xcd, 0x12, 0x34 });
    try testing.expectEqual(@as(u16, 0x1234), try d.deserializeInt(u16));
}

test "deserialize uint32" {
    var d = Deserializer.init(&.{ 0xce, 0x12, 0x34, 0x56, 0x78 });
    try testing.expectEqual(@as(u32, 0x12345678), try d.deserializeInt(u32));
}

test "deserialize uint64" {
    var d = Deserializer.init(&.{ 0xcf, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01 });
    try testing.expectEqual(@as(u64, 1), try d.deserializeInt(u64));
}

test "deserialize negative fixint" {
    var d = Deserializer.init(&.{0xff});
    try testing.expectEqual(@as(i8, -1), try d.deserializeInt(i8));

    var d2 = Deserializer.init(&.{0xe0});
    try testing.expectEqual(@as(i8, -32), try d2.deserializeInt(i8));
}

test "deserialize int8" {
    var d = Deserializer.init(&.{ 0xd0, @as(u8, @bitCast(@as(i8, -33))) });
    try testing.expectEqual(@as(i8, -33), try d.deserializeInt(i8));
}

test "deserialize int16" {
    const bytes = std.mem.toBytes(std.mem.nativeTo(u16, @bitCast(@as(i16, -200)), .big));
    var d = Deserializer.init(&(.{0xd1} ++ bytes));
    try testing.expectEqual(@as(i16, -200), try d.deserializeInt(i16));
}

test "deserialize float32" {
    const val: f32 = 1.5;
    const bits: u32 = @bitCast(val);
    const bytes = std.mem.toBytes(std.mem.nativeTo(u32, bits, .big));
    var d = Deserializer.init(&(.{0xca} ++ bytes));
    try testing.expect(@abs(try d.deserializeFloat(f32) - 1.5) < 0.001);
}

test "deserialize float64" {
    const val: f64 = 3.14;
    const bits: u64 = @bitCast(val);
    const bytes = std.mem.toBytes(std.mem.nativeTo(u64, bits, .big));
    var d = Deserializer.init(&(.{0xcb} ++ bytes));
    try testing.expect(@abs(try d.deserializeFloat(f64) - 3.14) < 0.001);
}

test "deserialize string" {
    var d = Deserializer.init(&.{ 0xa2, 'h', 'i' });
    const s = try d.deserializeString(testing.allocator);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("hi", s);
}

test "deserialize empty string" {
    var d = Deserializer.init(&.{0xa0});
    const s = try d.deserializeString(testing.allocator);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("", s);
}

test "deserialize nil" {
    var d = Deserializer.init(&.{0xc0});
    try d.deserializeVoid();
}

test "deserialize optional null" {
    var d = Deserializer.init(&.{0xc0});
    const val = try d.deserializeOptional(i32, testing.allocator);
    try testing.expectEqual(@as(?i32, null), val);
}

test "deserialize optional present" {
    var d = Deserializer.init(&.{42});
    const val = try d.deserializeOptional(i32, testing.allocator);
    try testing.expectEqual(@as(?i32, 42), val);
}

test "deserialize enum" {
    const Color = enum { red, green, blue };
    var d = Deserializer.init(&(.{0xa0 | 5} ++ "green".*));
    try testing.expectEqual(Color.green, try d.deserializeEnum(Color));
}

test "deserialize bytes bin8" {
    var d = Deserializer.init(&.{ 0xc4, 5, 'h', 'e', 'l', 'l', 'o' });
    const bytes = try d.deserializeBytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("hello", bytes);
}

test "deserialize bytes empty" {
    var d = Deserializer.init(&.{ 0xc4, 0 });
    const bytes = try d.deserializeBytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 0), bytes.len);
}

test "deserialize wrong type error" {
    var d = Deserializer.init(&.{ 0xa2, 'h', 'i' });
    try testing.expectError(error.WrongType, d.deserializeBool());
}

test "deserialize unexpected eof" {
    var d = Deserializer.init(&.{});
    try testing.expectError(error.UnexpectedEof, d.deserializeBool());
}

test "releases partial seq" {
    var d = Deserializer.init(&.{ 0x92, 0xa1, 'a', 0xa1 });
    try testing.expectError(error.UnexpectedEof, d.deserializeSeq([]const []const u8, testing.allocator));
}

test "deserialize overflow" {
    var d = Deserializer.init(&.{ 0xcd, 0x01, 0x00 }); // 256 as uint16
    try testing.expectError(error.Overflow, d.deserializeInt(u8));
}

test "skip deeply nested arrays" {
    const depth = 100_000;
    const input = try testing.allocator.alloc(u8, depth + 1);
    defer testing.allocator.free(input);
    @memset(input[0..depth], 0x91);
    input[depth] = 0;

    var d = Deserializer.init(input);
    const tag = try d.readByte();
    try skipByTag(&d, tag);
    try testing.expectEqual(input.len, d.pos);
}

test "map accepts every integer key encoding" {
    // {key: 1} with the key in each MessagePack integer format.
    inline for (.{
        .{ &[_]u8{0x00}, @as(i64, 0) },
        .{ &[_]u8{0x7f}, @as(i64, 127) },
        .{ &[_]u8{0xe0}, @as(i64, -32) },
        .{ &[_]u8{0xff}, @as(i64, -1) },
        .{ &[_]u8{ 0xcc, 0xff }, @as(i64, 255) },
        .{ &[_]u8{ 0xcd, 0x01, 0x00 }, @as(i64, 256) },
        .{ &[_]u8{ 0xce, 0x00, 0x01, 0x00, 0x00 }, @as(i64, 65536) },
        .{ &[_]u8{ 0xcf, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, @as(i64, std.math.maxInt(i64)) },
        .{ &[_]u8{ 0xd0, 0x80 }, @as(i64, -128) },
        .{ &[_]u8{ 0xd0, 0x05 }, @as(i64, 5) },
        .{ &[_]u8{ 0xd1, 0x80, 0x00 }, @as(i64, -32768) },
        .{ &[_]u8{ 0xd2, 0x80, 0x00, 0x00, 0x00 }, @as(i64, -2147483648) },
        .{ &[_]u8{ 0xd3, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, @as(i64, std.math.minInt(i64)) },
    }) |case| {
        const input = [_]u8{0x81} ++ case[0].* ++ [_]u8{0x01};
        var d = Deserializer.init(&input);
        var map = try core_deserialize.deserialize(std.AutoHashMap(i64, u8), testing.allocator, &d, .{});
        defer compat.deinitMap(&map, testing.allocator);
        try testing.expectEqual(@as(u32, 1), map.count());
        try testing.expectEqual(@as(?u8, 1), map.get(case[1]));
        try testing.expectEqual(input.len, d.pos);
    }
}

test "map accepts a uint64 key above the i64 range" {
    const input = [_]u8{ 0x81, 0xcf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 };
    var d = Deserializer.init(&input);
    var map = try core_deserialize.deserialize(std.AutoHashMap(u64, u8), testing.allocator, &d, .{});
    defer compat.deinitMap(&map, testing.allocator);
    try testing.expectEqual(@as(?u8, 1), map.get(std.math.maxInt(u64)));
}

test "integer map key is returned as decimal text" {
    var d = Deserializer.init(&.{ 0x82, 0xf7, 0x01, 0xcf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02 });
    var access = try d.deserializeStruct(struct {});
    try testing.expectEqualStrings("-9", (try access.nextKey(testing.allocator)).?);
    try access.skipValue();
    try testing.expectEqualStrings("18446744073709551615", (try access.nextKey(testing.allocator)).?);
    try access.skipValue();
    try testing.expectEqual(@as(?[]const u8, null), try access.nextKey(testing.allocator));
}

test "map rejects keys that are neither strings nor integers" {
    inline for (.{
        &[_]u8{0xc0}, // nil
        &[_]u8{0xc3}, // true
        &[_]u8{ 0xca, 0x3f, 0x80, 0x00, 0x00 }, // float32 1.0
        &[_]u8{ 0xc4, 0x01, 'a' }, // bin
        &[_]u8{0x90}, // empty array
        &[_]u8{0x80}, // empty map
    }) |key| {
        const input = [_]u8{0x81} ++ key.* ++ [_]u8{0x01};
        var d = Deserializer.init(&input);
        try testing.expectError(error.WrongType, core_deserialize.deserialize(std.AutoHashMap(i64, u8), testing.allocator, &d, .{}));
    }
}

test "truncated integer map key reports UnexpectedEof" {
    inline for (.{
        &[_]u8{ 0x81, 0xcd, 0x00 },
        &[_]u8{ 0x81, 0xcf, 0x00, 0x00 },
        &[_]u8{ 0x81, 0xd3 },
    }) |input| {
        var d = Deserializer.init(input);
        try testing.expectError(error.UnexpectedEof, core_deserialize.deserialize(std.AutoHashMap(i64, u8), testing.allocator, &d, .{}));
    }
}

test "integer map key outside the key type is rejected" {
    inline for (.{
        &[_]u8{ 0x81, 0xcd, 0x01, 0x2c, 0x01 }, // {300: 1}
        &[_]u8{ 0x81, 0xff, 0x01 }, // {-1: 1}
    }) |input| {
        var d = Deserializer.init(input);
        try testing.expectError(error.WrongType, core_deserialize.deserialize(std.AutoHashMap(u8, u8), testing.allocator, &d, .{}));
    }
}

test "skip extension rejects truncation and oversized ext32" {
    const fixtures = [_][]const u8{
        &.{ 0xc7, 0, 1 },
        &.{ 0xc7, 2, 1, 0xc1, 0xc1 },
        &.{ 0xc8, 0, 2, 1, 0xc1, 0xc1 },
        &.{ 0xc9, 0, 0, 0, 2, 1, 0xc1, 0xc1 },
        &.{ 0xd4, 1, 0xc1 },
        &.{ 0xd5, 1, 0xc1, 0xc1 },
        &.{ 0xd6, 0xff, 0, 0, 0, 42 },
        &.{ 0xd7, 0xff, 0, 0, 0, 0, 0, 0, 0, 42 },
        &.{ 0xd8, 1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1, 0xc1 },
    };
    for (fixtures) |fixture| {
        var complete = Deserializer.init(fixture);
        try complete.skipValue();
        try testing.expectEqual(fixture.len, complete.pos);
        for (0..fixture.len) |end| {
            var truncated = Deserializer.init(fixture[0..end]);
            try testing.expectError(error.UnexpectedEof, truncated.skipValue());
        }
    }
    var oversized = Deserializer.init(&.{ 0xc9, 0xff, 0xff, 0xff, 0xff, 1 });
    try testing.expectError(error.UnexpectedEof, oversized.skipValue());
    var reserved = Deserializer.init(&.{0xc1});
    try testing.expectError(error.UnexpectedTag, reserved.skipValue());
}

test "direct seq depth unwinds after a child error" {
    const T = struct { a: u8 };
    var d = Deserializer.initWith(&.{ 0x91, 0x81, 0xa1, 'a', 1 }, .{ .max_depth = 1 });
    try testing.expectError(error.MaxDepthExceeded, d.deserializeSeq([]T, testing.allocator));
    try testing.expectEqual(@as(usize, 0), d.depth);
}
