const std = @import("std");
const compat = @import("compat");

const Allocator = std.mem.Allocator;

pub const ParseError = error{
    OutOfMemory,
    UnexpectedToken,
    UnexpectedEof,
    InvalidNumber,
    InvalidString,
    DuplicateKey,
    InvalidEscape,
    InvalidUnicode,
};

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    array: []const Value,
    table: Table,

    pub fn deinit(self: *const Value, allocator: Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |*elem| elem.deinit(allocator);
                allocator.free(arr);
            },
            .table => |*t| {
                var it = t.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                var mut: Table = t.*;
                mut.deinit(allocator);
            },
            .boolean, .integer, .float => {},
        }
    }
};

pub const Table = compat.StringArrayHashMap(Value);

pub fn parse(allocator: Allocator, input: []const u8) ParseError!Table {
    var metadata = std.heap.ArenaAllocator.init(allocator);
    defer metadata.deinit();
    var p = Parser{
        .metadata = metadata.allocator(),
        .input = input,
        .pos = 0,
        .allocator = allocator,
    };
    return p.parseDocument();
}

const Parser = struct {
    input: []const u8,
    pos: usize,
    allocator: Allocator,

    metadata: Allocator,
    section: usize = 0,

    // The public value tree deliberately does not distinguish an inline table
    // from a named table, or an ordinary array from an array of tables.
    // Keep that distinction only while parsing. Keys borrow the owned strings
    // in the value tree; nodes live in a separate arena, so growing either
    // a table or an array of tables cannot invalidate their identity.
    const Origin = enum { implicit, explicit, dotted, array };
    const Scope = struct {
        origin: Origin = .implicit,
        section: usize = 0,
        children: compat.StringHashMapUnmanaged(*Scope) = .empty,
    };
    const Cursor = struct { table: *Table, scope: *Scope };

    fn addScope(self: *Parser, parent: *Scope, key: []const u8, origin: Origin) ParseError!*Scope {
        const scope = try self.metadata.create(Scope);
        scope.* = .{ .origin = origin, .section = self.section };
        try parent.children.put(self.metadata, key, scope);
        return scope;
    }

    fn getOrPutOwned(self: *Parser, table: *Table, key: []const u8) ParseError!Table.GetOrPutResult {
        const copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(copy);
        const result = try table.getOrPut(self.allocator, copy);
        if (result.found_existing) self.allocator.free(copy) else {
            result.key_ptr.* = copy;
            result.value_ptr.* = .{ .boolean = false };
        }
        return result;
    }

    fn parseDocument(self: *Parser) ParseError!Table {
        var root: Table = .empty;
        errdefer freeTable(self.allocator, &root);

        var root_scope: Scope = .{};
        const top: Cursor = .{ .table = &root, .scope = &root_scope };
        var current = top;
        while (self.pos < self.input.len) {
            try self.skipTrivia();
            if (self.pos >= self.input.len) break;

            switch (self.input[self.pos]) {
                '[' => {
                    self.section += 1;
                    current = try self.parseHeader(top);
                },
                else => try self.parseKeyValue(current, false),
            }
        }
        return root;
    }

    fn parseHeader(self: *Parser, root: Cursor) ParseError!Cursor {
        self.pos += 1;
        const is_array = self.pos < self.input.len and self.input[self.pos] == '[';
        if (is_array) self.pos += 1;
        self.skipWhitespace();
        const path = try self.parseDottedKey();
        defer {
            for (path) |segment| self.allocator.free(segment);
            self.allocator.free(path);
        }
        self.skipWhitespace();
        const close: []const u8 = if (is_array) "]]" else "]";
        if (!std.mem.startsWith(u8, self.input[self.pos..], close)) return error.UnexpectedToken;
        self.pos += close.len;
        self.skipWhitespace();
        try self.skipOptionalComment();
        try self.expectNewlineOrEof();

        var parent = root;
        for (path[0 .. path.len - 1]) |key| parent = try self.descend(parent, key, false);
        const key = path[path.len - 1];
        const gop = try self.getOrPutOwned(parent.table, key);
        const origin: Origin = if (is_array) .array else .explicit;
        const scope = if (gop.found_existing) blk: {
            const scope = parent.scope.children.get(key) orelse return error.DuplicateKey;
            if (is_array) {
                if (scope.origin != .array) return error.DuplicateKey;
                // Child declarations now refer to the new last element.
                scope.children.clearRetainingCapacity();
            } else {
                if (scope.origin != .implicit) return error.DuplicateKey;
                scope.origin = .explicit;
            }
            break :blk scope;
        } else blk: {
            gop.value_ptr.* = if (is_array) .{ .array = &.{} } else .{ .table = .empty };
            break :blk try self.addScope(parent.scope, gop.key_ptr.*, origin);
        };

        if (!is_array) return .{ .table = &gop.value_ptr.table, .scope = scope };
        const old = gop.value_ptr.array;
        const rows = try self.allocator.alloc(Value, old.len + 1);
        @memcpy(rows[0..old.len], old);
        rows[old.len] = .{ .table = .empty };
        self.allocator.free(old);
        gop.value_ptr.* = .{ .array = rows };
        return .{ .table = &rows[rows.len - 1].table, .scope = scope };
    }

    fn descend(self: *Parser, parent: Cursor, key: []const u8, dotted: bool) ParseError!Cursor {
        const gop = try self.getOrPutOwned(parent.table, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .table = .empty };
            const scope = try self.addScope(parent.scope, gop.key_ptr.*, if (dotted) .dotted else .implicit);
            return .{ .table = &gop.value_ptr.table, .scope = scope };
        }
        // Values assigned with '=' never create a mutable namespace, even
        // when they happen to have table or array type.
        const scope = parent.scope.children.get(key) orelse return error.DuplicateKey;
        if (dotted) {
            if (scope.origin != .implicit and !(scope.origin == .dotted and scope.section == self.section))
                return error.DuplicateKey;
            scope.origin = .dotted;
            scope.section = self.section;
        } else if (scope.origin == .array) {
            const rows = @constCast(gop.value_ptr.array);
            return .{ .table = &rows[rows.len - 1].table, .scope = scope };
        }
        return .{ .table = &gop.value_ptr.table, .scope = scope };
    }

    fn parseKeyValue(self: *Parser, table: Cursor, in_line: bool) ParseError!void {
        const path = try self.parseDottedKey();
        defer {
            for (path) |seg| self.allocator.free(seg);
            self.allocator.free(path);
        }
        self.skipWhitespace();
        if (self.pos >= self.input.len or self.input[self.pos] != '=') return error.UnexpectedToken;
        self.pos += 1;
        self.skipWhitespace();
        const value = try self.parseValue();
        errdefer value.deinit(self.allocator);
        if (!in_line) {
            self.skipWhitespace();
            try self.skipOptionalComment();
            try self.expectNewlineOrEof();
        }
        var target = table;
        for (path[0 .. path.len - 1]) |key| target = try self.descend(target, key, true);
        const gop = try self.getOrPutOwned(target.table, path[path.len - 1]);
        if (gop.found_existing) return error.DuplicateKey;
        gop.value_ptr.* = value;
    }

    fn parseDottedKey(self: *Parser) ParseError![]const []const u8 {
        var segments: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (segments.items) |s| self.allocator.free(s);
            segments.deinit(self.allocator);
        }

        const first = try self.parseKey();
        segments.append(self.allocator, first) catch {
            self.allocator.free(first);
            return error.OutOfMemory;
        };

        while (true) {
            self.skipWhitespace();
            if (self.pos == self.input.len or self.input[self.pos] != '.') break;
            self.pos += 1;
            self.skipWhitespace();
            const seg = try self.parseKey();
            segments.append(self.allocator, seg) catch {
                self.allocator.free(seg);
                return error.OutOfMemory;
            };
        }

        return segments.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    }

    fn parseKey(self: *Parser) ParseError![]const u8 {
        if (self.pos >= self.input.len) return error.UnexpectedEof;
        const c = self.input[self.pos];
        if (c == '"') return self.parseBasicString();
        if (c == '\'') return self.parseLiteralString();
        return self.parseBareKey();
    }

    fn parseBareKey(self: *Parser) ParseError![]const u8 {
        const start = self.pos;
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (isBareKeyChar(c)) {
                self.pos += 1;
            } else {
                break;
            }
        }
        if (self.pos == start) return error.UnexpectedToken;
        const key = self.input[start..self.pos];
        return self.allocator.dupe(u8, key) catch return error.OutOfMemory;
    }

    fn parseValue(self: *Parser) ParseError!Value {
        if (self.pos >= self.input.len) return error.UnexpectedEof;
        const c = self.input[self.pos];

        if (c == '"') {
            // Could be basic string or multiline basic string.
            if (self.pos + 2 < self.input.len and self.input[self.pos + 1] == '"' and self.input[self.pos + 2] == '"') {
                const s = try self.parseMultilineBasicString();
                return .{ .string = s };
            }
            const s = try self.parseBasicString();
            return .{ .string = s };
        }
        if (c == '\'') {
            if (self.pos + 2 < self.input.len and self.input[self.pos + 1] == '\'' and self.input[self.pos + 2] == '\'') {
                const s = try self.parseMultilineLiteralString();
                return .{ .string = s };
            }
            const s = try self.parseLiteralString();
            return .{ .string = s };
        }
        if (c == 't') return self.parseTrueLiteral();
        if (c == 'f') return self.parseFalseLiteral();
        if (c == '[') return self.parseInlineArray();
        if (c == '{') return self.parseInlineTable();
        if (c == 'i' or c == 'n') return self.parseSpecialFloat();
        if (c == '+' or c == '-') {
            if (self.pos + 1 < self.input.len) {
                const next = self.input[self.pos + 1];
                if (next == 'i' or next == 'n') return self.parseSpecialFloat();
            }
        }
        // Number (integer or float).
        return self.parseNumber();
    }

    const TextKind = enum { basic, literal, multiline_basic, multiline_literal, comment };

    // The grammar outside strings and comments is ASCII. Validate raw text as
    // we consume it, so escapes are never mistaken for raw control characters.
    fn rawText(self: *Parser, comptime kind: TextKind) ParseError![]const u8 {
        const start = self.pos;
        const multiline = kind == .multiline_basic or kind == .multiline_literal;
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            // The caller already classified the first byte. In particular a
            // single quote inside a multiline string is content, not a delimiter.
            if (self.pos != start and switch (kind) {
                .basic, .multiline_basic => c == '"' or c == '\\',
                .literal, .multiline_literal => c == '\'',
                .comment => c == '\r' or c == '\n',
            }) break;
            if (c >= 0x80) {
                const n = std.unicode.utf8ByteSequenceLength(c) catch return error.InvalidUnicode;
                const remaining = self.input[self.pos..];
                if (remaining.len < n) return error.InvalidUnicode;
                _ = std.unicode.utf8Decode(remaining[0..n]) catch return error.InvalidUnicode;
                self.pos += n;
            } else if (c == '\r' and multiline) {
                if (!self.eatNewline()) return error.InvalidString;
            } else {
                const allowed = switch (c) {
                    '\t', 0x20...0x7e => true,
                    '\n' => multiline,
                    else => false,
                };
                if (!allowed) return if (kind == .comment) error.UnexpectedToken else error.InvalidString;
                self.pos += 1;
            }
        }
        return self.input[start..self.pos];
    }

    fn parseBasicString(self: *Parser) ParseError![]const u8 {
        self.pos += 1; // skip opening "
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (c == '"') {
                self.pos += 1;
                return out.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
            }
            if (c == '\\') {
                self.pos += 1;
                try self.parseEscape(&out);
            } else {
                try out.appendSlice(self.allocator, try self.rawText(.basic));
            }
        }
        return error.UnexpectedEof;
    }

    fn parseLiteralString(self: *Parser) ParseError![]const u8 {
        self.pos += 1; // skip opening '
        const start = self.pos;
        while (self.pos < self.input.len) {
            if (self.input[self.pos] == '\'') {
                const result = self.allocator.dupe(u8, self.input[start..self.pos]) catch return error.OutOfMemory;
                self.pos += 1;
                return result;
            }
            _ = try self.rawText(.literal);
        }
        return error.UnexpectedEof;
    }

    fn parseMultilineBasicString(self: *Parser) ParseError![]const u8 {
        self.pos += 3; // skip """
        // Skip immediate newline after opening delimiter.
        if (self.pos < self.input.len and self.input[self.pos] == '\n') {
            self.pos += 1;
        } else if (self.pos + 1 < self.input.len and self.input[self.pos] == '\r' and self.input[self.pos + 1] == '\n') {
            self.pos += 2;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.pos < self.input.len) {
            if (self.pos + 2 < self.input.len and self.input[self.pos] == '"' and self.input[self.pos + 1] == '"' and self.input[self.pos + 2] == '"') {
                self.pos += 3;
                return out.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
            }
            const c = self.input[self.pos];
            if (c == '\\') {
                self.pos += 1;
                const after_slash = self.pos;
                self.skipWhitespace();
                if (self.eatNewline()) {
                    while (true) {
                        self.skipWhitespace();
                        if (!self.eatNewline()) break;
                    }
                } else {
                    self.pos = after_slash;
                    try self.parseEscape(&out);
                }
            } else {
                try out.appendSlice(self.allocator, try self.rawText(.multiline_basic));
            }
        }
        return error.UnexpectedEof;
    }

    fn parseMultilineLiteralString(self: *Parser) ParseError![]const u8 {
        self.pos += 3; // skip '''
        if (self.pos < self.input.len and self.input[self.pos] == '\n') {
            self.pos += 1;
        } else if (self.pos + 1 < self.input.len and self.input[self.pos] == '\r' and self.input[self.pos + 1] == '\n') {
            self.pos += 2;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.pos < self.input.len) {
            if (self.pos + 2 < self.input.len and self.input[self.pos] == '\'' and self.input[self.pos + 1] == '\'' and self.input[self.pos + 2] == '\'') {
                self.pos += 3;
                return out.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
            }
            try out.appendSlice(self.allocator, try self.rawText(.multiline_literal));
        }
        return error.UnexpectedEof;
    }

    fn parseEscape(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        if (self.pos >= self.input.len) return error.UnexpectedEof;
        const c = self.input[self.pos];
        self.pos += 1;
        switch (c) {
            'b' => out.append(self.allocator, 0x08) catch return error.OutOfMemory,
            't' => out.append(self.allocator, '\t') catch return error.OutOfMemory,
            'n' => out.append(self.allocator, '\n') catch return error.OutOfMemory,
            'f' => out.append(self.allocator, 0x0c) catch return error.OutOfMemory,
            'r' => out.append(self.allocator, '\r') catch return error.OutOfMemory,
            '"' => out.append(self.allocator, '"') catch return error.OutOfMemory,
            '\\' => out.append(self.allocator, '\\') catch return error.OutOfMemory,
            'u' => try self.parseUnicodeEscape(out, 4),
            'U' => try self.parseUnicodeEscape(out, 8),
            else => return error.InvalidEscape,
        }
    }

    fn parseUnicodeEscape(self: *Parser, out: *std.ArrayList(u8), comptime len: u8) ParseError!void {
        if (self.pos + len > self.input.len) return error.UnexpectedEof;
        // `\U` carries eight hex digits, so accumulate in u32: the scalar range
        // does not fit them and a u21 accumulator overflows before the check.
        var cp: u32 = 0;
        for (0..len) |_| {
            const d = hexDigit(self.input[self.pos]) orelse return error.InvalidUnicode;
            cp = cp * 16 + d;
            self.pos += 1;
        }
        if (cp > 0x10FFFF) return error.InvalidUnicode;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch return error.InvalidUnicode;
        out.appendSlice(self.allocator, buf[0..n]) catch return error.OutOfMemory;
    }

    fn parseTrueLiteral(self: *Parser) ParseError!Value {
        if (self.pos + 4 > self.input.len or !std.mem.eql(u8, self.input[self.pos..][0..4], "true"))
            return error.UnexpectedToken;
        self.pos += 4;
        return .{ .boolean = true };
    }

    fn parseFalseLiteral(self: *Parser) ParseError!Value {
        if (self.pos + 5 > self.input.len or !std.mem.eql(u8, self.input[self.pos..][0..5], "false"))
            return error.UnexpectedToken;
        self.pos += 5;
        return .{ .boolean = false };
    }

    fn parseSpecialFloat(self: *Parser) ParseError!Value {
        // inf, +inf, -inf, nan, +nan, -nan
        const remaining = self.input[self.pos..];
        const cases = [_]struct { prefix: []const u8, val: f64 }{
            .{ .prefix = "+inf", .val = std.math.inf(f64) },
            .{ .prefix = "-inf", .val = -std.math.inf(f64) },
            .{ .prefix = "inf", .val = std.math.inf(f64) },
            .{ .prefix = "+nan", .val = std.math.nan(f64) },
            .{ .prefix = "-nan", .val = std.math.nan(f64) },
            .{ .prefix = "nan", .val = std.math.nan(f64) },
        };
        for (cases) |case| {
            if (remaining.len >= case.prefix.len and std.mem.eql(u8, remaining[0..case.prefix.len], case.prefix)) {
                self.pos += case.prefix.len;
                try self.endNumber();
                return .{ .float = case.val };
            }
        }
        return error.UnexpectedToken;
    }

    fn eat(self: *Parser, c: u8) bool {
        if (self.pos == self.input.len or self.input[self.pos] != c) return false;
        self.pos += 1;
        return true;
    }

    fn digits(self: *Parser, base: u8) ParseError!void {
        while (true) {
            if (self.pos == self.input.len) return error.InvalidNumber;
            if (!isDigit(self.input[self.pos], base)) return error.InvalidNumber;
            self.pos += 1;
            if (self.eat('_')) continue; // An underscore must be followed by another digit.
            if (self.pos == self.input.len or !isDigit(self.input[self.pos], base)) return;
        }
    }

    fn isDigit(c: u8, base: u8) bool {
        _ = std.fmt.charToDigit(c, base) catch return false;
        return true;
    }

    fn endNumber(self: *Parser) ParseError!void {
        if (self.pos < self.input.len) switch (self.input[self.pos]) {
            ' ', '\t', '\r', '\n', '#', ',', ']', '}' => {},
            else => return error.InvalidNumber,
        };
    }

    fn parseNumber(self: *Parser) ParseError!Value {
        const start = self.pos;
        const signed = self.eat('+') or self.eat('-');
        const whole = self.pos;
        if (self.input.len - whole >= 2 and self.input[whole] == '0') {
            const base: u8 = switch (self.input[whole + 1]) {
                'b' => 2,
                'o' => 8,
                'x' => 16,
                else => 0,
            };
            if (base != 0) {
                if (signed) return error.InvalidNumber;
                self.pos += 2;
                try self.digits(base);
                try self.endNumber();
                return .{ .integer = std.fmt.parseInt(i64, self.input[whole + 2 .. self.pos], base) catch return error.InvalidNumber };
            }
        }

        try self.digits(10);
        if (self.input[whole] == '0' and self.pos - whole > 1) return error.InvalidNumber;
        const fraction = self.eat('.');
        if (fraction) try self.digits(10);
        const exponent = self.eat('e') or self.eat('E');
        if (exponent) {
            _ = self.eat('+') or self.eat('-');
            try self.digits(10);
        }
        try self.endNumber();
        const raw = self.input[start..self.pos];
        if (fraction or exponent) return .{ .float = std.fmt.parseFloat(f64, raw) catch return error.InvalidNumber };
        return .{ .integer = std.fmt.parseInt(i64, raw, 10) catch return error.InvalidNumber };
    }

    fn parseInlineArray(self: *Parser) ParseError!Value {
        self.pos += 1; // skip '['
        var items: std.ArrayList(Value) = .empty;
        errdefer {
            for (items.items) |*v| v.deinit(self.allocator);
            items.deinit(self.allocator);
        }

        try self.skipTrivia();
        if (self.pos < self.input.len and self.input[self.pos] == ']') {
            self.pos += 1;
            const empty = items.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
            return .{ .array = empty };
        }

        while (true) {
            const val = try self.parseValue();
            items.append(self.allocator, val) catch {
                val.deinit(self.allocator);
                return error.OutOfMemory;
            };
            try self.skipTrivia();
            if (self.pos >= self.input.len) return error.UnexpectedEof;
            if (self.input[self.pos] == ',') {
                self.pos += 1;
                try self.skipTrivia();
                if (self.pos < self.input.len and self.input[self.pos] == ']') {
                    self.pos += 1;
                    break;
                }
                continue;
            }
            if (self.input[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            return error.UnexpectedToken;
        }

        const arr = items.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
        return .{ .array = arr };
    }

    fn parseInlineTable(self: *Parser) ParseError!Value {
        self.pos += 1; // skip '{'
        var table: Table = .empty;
        errdefer freeTable(self.allocator, &table);
        var scope: Scope = .{};

        self.skipWhitespace();
        if (self.pos < self.input.len and self.input[self.pos] == '}') {
            self.pos += 1;
            return .{ .table = table };
        }

        while (true) {
            self.skipWhitespace();
            try self.parseKeyValue(.{ .table = &table, .scope = &scope }, true);
            self.skipWhitespace();
            if (self.pos >= self.input.len) return error.UnexpectedEof;
            if (self.input[self.pos] == ',') {
                self.pos += 1;
                continue;
            }
            if (self.input[self.pos] == '}') {
                self.pos += 1;
                break;
            }
            return error.UnexpectedToken;
        }

        return .{ .table = table };
    }

    // Whitespace and comment helpers.

    fn skipWhitespace(self: *Parser) void {
        while (self.pos < self.input.len and (self.input[self.pos] == ' ' or self.input[self.pos] == '\t')) {
            self.pos += 1;
        }
    }

    fn eatNewline(self: *Parser) bool {
        if (self.pos == self.input.len) return false;
        if (self.input[self.pos] == '\n') {
            self.pos += 1;
            return true;
        }
        if (std.mem.startsWith(u8, self.input[self.pos..], "\r\n")) {
            self.pos += 2;
            return true;
        }
        return false;
    }

    fn skipTrivia(self: *Parser) ParseError!void {
        while (true) {
            self.skipWhitespace();
            try self.skipOptionalComment();
            if (!self.eatNewline()) return;
        }
    }

    fn skipOptionalComment(self: *Parser) ParseError!void {
        if (self.pos < self.input.len and self.input[self.pos] == '#')
            _ = try self.rawText(.comment);
    }

    fn expectNewlineOrEof(self: *Parser) ParseError!void {
        if (self.pos != self.input.len and !self.eatNewline()) return error.UnexpectedToken;
    }
};

fn freeTable(allocator: Allocator, table: *Table) void {
    var it = table.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit(allocator);
    }
    table.deinit(allocator);
}

fn isBareKeyChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
}

fn hexDigit(c: u8) ?u21 {
    if (c >= '0' and c <= '9') return @intCast(c - '0');
    if (c >= 'a' and c <= 'f') return @intCast(c - 'a' + 10);
    if (c >= 'A' and c <= 'F') return @intCast(c - 'A' + 10);
    return null;
}

// Tests.

const testing = std.testing;

fn expectString(table: Table, key: []const u8, expected: []const u8) !void {
    const val = table.get(key) orelse return error.MissingField;
    try testing.expectEqualStrings(expected, val.string);
}

fn expectInt(table: Table, key: []const u8, expected: i64) !void {
    const val = table.get(key) orelse return error.MissingField;
    try testing.expectEqual(expected, val.integer);
}

fn expectFloat(table: Table, key: []const u8, expected: f64) !void {
    const val = table.get(key) orelse return error.MissingField;
    try testing.expect(@abs(val.float - expected) < 0.001);
}

fn expectBool(table: Table, key: []const u8, expected: bool) !void {
    const val = table.get(key) orelse return error.MissingField;
    try testing.expectEqual(expected, val.boolean);
}

const MissingField = error{MissingField};

test "basic key-value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "key = \"value\"\n");
    try expectString(t, "key", "value");
}

test "integer values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = 42\nb = -17\nc = +99\n");
    try expectInt(t, "a", 42);
    try expectInt(t, "b", -17);
    try expectInt(t, "c", 99);
}

test "integer with underscores" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = 1_000_000\n");
    try expectInt(t, "a", 1_000_000);
}

test "hex octal binary integers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "hex = 0xFF\noct = 0o77\nbin = 0b1010\n");
    try expectInt(t, "hex", 255);
    try expectInt(t, "oct", 63);
    try expectInt(t, "bin", 10);
}

test "float values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = 3.14\nb = -0.5\nc = 1e10\nd = 1.5e-3\n");
    try expectFloat(t, "a", 3.14);
    try expectFloat(t, "b", -0.5);
    try expectFloat(t, "c", 1e10);
    try expectFloat(t, "d", 1.5e-3);
}

test "special float values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = inf\nb = -inf\nc = nan\n");
    const a = t.get("a") orelse return error.MissingField;
    try testing.expect(std.math.isInf(a.float));
    const b = t.get("b") orelse return error.MissingField;
    try testing.expect(std.math.isInf(b.float) and b.float < 0);
    const cv = t.get("c") orelse return error.MissingField;
    try testing.expect(std.math.isNan(cv.float));
}

test "boolean values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = true\nb = false\n");
    try expectBool(t, "a", true);
    try expectBool(t, "b", false);
}

test "basic string escapes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = \"hello\\nworld\"\n");
    try expectString(t, "a", "hello\nworld");
}

test "literal string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = 'no\\escapes'\n");
    try expectString(t, "a", "no\\escapes");
}

test "multiline basic string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = \"\"\"\nhello\nworld\"\"\"\n");
    try expectString(t, "a", "hello\nworld");
}

test "multiline literal string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = '''\nhello\nworld'''\n");
    try expectString(t, "a", "hello\nworld");
}

test "unicode escape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = \"\\u0041\"\n");
    try expectString(t, "a", "A");
}

test "large unicode escape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = \"\\U0001F600\"\n");
    try expectString(t, "a", "\u{1F600}");
}

test "dotted keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a.b.c = 42\n");
    const a = t.get("a") orelse return error.MissingField;
    const b = a.table.get("b") orelse return error.MissingField;
    try testing.expectEqual(@as(i64, 42), b.table.get("c").?.integer);
}

test "table header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(),
        \\[server]
        \\host = "localhost"
        \\port = 8080
        \\
    );
    const server = t.get("server") orelse return error.MissingField;
    try expectString(server.table, "host", "localhost");
    try expectInt(server.table, "port", 8080);
}

test "nested table headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(),
        \\[a.b]
        \\c = 1
        \\
    );
    const a = t.get("a") orelse return error.MissingField;
    const b = a.table.get("b") orelse return error.MissingField;
    try expectInt(b.table, "c", 1);
}

test "array of tables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(),
        \\[[items]]
        \\name = "a"
        \\
        \\[[items]]
        \\name = "b"
        \\
    );
    const items = t.get("items") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 2), items.array.len);
    try expectString(items.array[0].table, "name", "a");
    try expectString(items.array[1].table, "name", "b");
}

test "inline table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "point = {x = 1, y = 2}\n");
    const point = t.get("point") orelse return error.MissingField;
    try expectInt(point.table, "x", 1);
    try expectInt(point.table, "y", 2);
}

test "inline array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "nums = [1, 2, 3]\n");
    const nums = t.get("nums") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 3), nums.array.len);
    try testing.expectEqual(@as(i64, 1), nums.array[0].integer);
    try testing.expectEqual(@as(i64, 2), nums.array[1].integer);
    try testing.expectEqual(@as(i64, 3), nums.array[2].integer);
}

test "empty inline array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = []\n");
    const a = t.get("a") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 0), a.array.len);
}

test "comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(),
        \\# A comment
        \\key = "val" # inline comment
        \\
    );
    try expectString(t, "key", "val");
}

test "duplicate key error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = parse(arena.allocator(), "a = 1\na = 2\n");
    try testing.expectError(error.DuplicateKey, result);
}

test "quoted keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "\"key with spaces\" = 42\n");
    try expectInt(t, "key with spaces", 42);
}

test "empty string value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = \"\"\n");
    try expectString(t, "a", "");
}

test "trailing comma in array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "a = [1, 2,]\n");
    const a = t.get("a") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 2), a.array.len);
}

test "multiline array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(),
        \\a = [
        \\  1,
        \\  2,
        \\  3,
        \\]
        \\
    );
    const a = t.get("a") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 3), a.array.len);
}

test "root keys and table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(),
        \\title = "config"
        \\
        \\[db]
        \\host = "localhost"
        \\
    );
    try expectString(t, "title", "config");
    const db = t.get("db") orelse return error.MissingField;
    try expectString(db.table, "host", "localhost");
}

test "empty document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "");
    try testing.expectEqual(@as(usize, 0), t.count());
}

test "empty table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "[empty]\n");
    const empty = t.get("empty") orelse return error.MissingField;
    try testing.expectEqual(@as(usize, 0), empty.table.count());
}

test "unicode escape above the scalar range is rejected, not truncated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "a = \"\\UFFFFFFFF\"\n",
        "a = \"\"\"\\UFFFFFFFF\"\"\"\n",
        "a = \"\\U00110000\"\n",
        "a = \"\\UD800FFFF\"\n",
    }) |input| {
        try testing.expectError(error.InvalidUnicode, parse(arena.allocator(), input));
    }
    const t = try parse(arena.allocator(), "a = \"\\U0001F600\"\nb = \"\\u00e9\"\n");
    try testing.expectEqualStrings("\u{1F600}", t.get("a").?.string);
    try testing.expectEqualStrings("\u{00e9}", t.get("b").?.string);
}

test "numeric syntax rejects malformed tokens before converting their values" {
    for ([_][]const u8{
        "1.e2",    "1e__23",              ".12345",               "123_",               "01",   "+01",  "-0_1",   "-0x1",
        "+0o7",    "+0b1",                "0x_1",                 "0x1_",               "1_.0", "1._0", "0b1__0", "1e+_1",
        "1.",      "1e",                  "1e-",                  "0x",                 "0b2",  "0o8",  "0x1g",   "1foo=2",
        "+infx=1", "9223372036854775808", "-9223372036854775809", "0x8000000000000000",
    }) |literal| {
        var buf: [64]u8 = undefined;
        const input = try std.fmt.bufPrint(&buf, "x={s}", .{literal});
        try testing.expectError(error.InvalidNumber, parse(testing.allocator, input));
    }
}

test "numeric values preserve signs, boundaries and base-specific digit separators" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "i=[+9_223_372_036_854_775_807,-9223372036854775808,-0,0b10_01,0o7_0,0xF_f]\n" ++
        "f=[-0.0,1.0_5E+0_2,2e-2,inf,-inf,+nan]\nz=0x" ++ "0000_0000_0001 # valid integer\n");
    const i = t.get("i").?.array;
    for ([_]i64{ std.math.maxInt(i64), std.math.minInt(i64), 0, 9, 56, 255 }, i) |want, value| {
        try testing.expectEqual(want, value.integer);
    }
    const f = t.get("f").?.array;
    try testing.expectEqual(@as(u64, 1) << 63, @as(u64, @bitCast(f[0].float)));
    try testing.expectEqual(@as(f64, 105), f[1].float);
    try testing.expectEqual(@as(f64, 0.02), f[2].float);
    try testing.expectEqual(std.math.inf(f64), f[3].float);
    try testing.expectEqual(-std.math.inf(f64), f[4].float);
    try testing.expect(std.math.isNan(f[5].float));
    try testing.expectEqual(@as(i64, 1), t.get("z").?.integer);
}

test "table declarations cannot redefine dotted keys or extend assigned values" {
    const invalid = [_][]const u8{
        "[a]\n[a]",
        "[a.b]\n[a]\n[a]",
        "a.b = 1\n[a]",
        "a = {}\n[a.b]",
        "a = [{x=1}]\n[[a]]",
        "a = [{x=1}]\n[a.b]",
        "a = []\n[[a.b]]",
        "a = {}\na.b = 1",
        "a = {b = {}, b.c = 1}",
        "[a.b.c]\n[a]\nb.c.x = 1",
        "[[a]]\n[a.b]\n[a.b]",
        "[a]\n[[a]]",
        "[[a]]\n[a]",
    };
    for (invalid) |source| {
        try testing.expectError(error.DuplicateKey, parse(testing.allocator, source));
    }
}

fn checkTableScopes(allocator: Allocator) !void {
    var table = try parse(allocator,
        \\[a.b]
        \\x = 1
        \\[a]
        \\pair.left = 2
        \\pair.right = 3
        \\quoted = { "b.c" = 4, b.c = 5, b.d = 6 }
        \\[[a.rows]]
        \\[[a.rows.items]]
        \\[a.rows.items.meta]
        \\id = 7
        \\[[a.rows.items]]
        \\[a.rows.items.meta]
        \\id = 8
        \\[[a.rows]]
        \\[[a.rows.items]]
        \\[a.rows.items.meta]
        \\id = 9
    );
    defer freeTable(allocator, &table);
    const a = table.get("a").?.table;
    try expectInt(a.get("b").?.table, "x", 1);
    try expectInt(a.get("pair").?.table, "left", 2);
    try expectInt(a.get("pair").?.table, "right", 3);
    const quoted = a.get("quoted").?.table;
    try expectInt(quoted, "b.c", 4);
    try expectInt(quoted.get("b").?.table, "c", 5);
    try expectInt(quoted.get("b").?.table, "d", 6);
    const rows = a.get("rows").?.array;
    try testing.expectEqual(@as(usize, 2), rows.len);
    const first = rows[0].table.get("items").?.array;
    const second = rows[1].table.get("items").?.array;
    try testing.expectEqual(@as(usize, 2), first.len);
    try testing.expectEqual(@as(usize, 1), second.len);
    try expectInt(first[0].table.get("meta").?.table, "id", 7);
    try expectInt(first[1].table.get("meta").?.table, "id", 8);
    try expectInt(second[0].table.get("meta").?.table, "id", 9);
}

test "table provenance follows each array element and releases scratch state" {
    try testing.checkAllAllocationFailures(testing.allocator, checkTableScopes, .{});
}

test "document statements need a line ending, including after comments" {
    for ([_][]const u8{
        "a=1 b=2",  "[a] b=2", "[[a]] b=2", "a=[][b]",        "[a][b]",
        "a=1\rb=2", "\r",      "#note\r",   "a=1 #note\rb=2",
    }) |doc| try testing.expectError(error.UnexpectedToken, parse(testing.allocator, doc));
    for ([_][]const u8{ "\"a\nb\"=1", "['a\rb']", "a='one\ntwo'" }) |doc|
        try testing.expectError(error.InvalidString, parse(testing.allocator, doc));
    try testing.expectError(error.InvalidNumber, parse(testing.allocator, "a=[1,\r2]"));
    var t = try parse(testing.allocator, "# comment\r\n[a]\r\nb = [ # first\n# second\n1, # last\r\n] # eof");
    defer freeTable(testing.allocator, &t);
    try testing.expectEqual(@as(i64, 1), t.get("a").?.table.get("b").?.array[0].integer);
}

test "horizontal whitespace on either side of key dots" {
    var t = try parse(testing.allocator, "[a \t. 'b']\n c \t. d = { e \t. f = 2 }");
    defer freeTable(testing.allocator, &t);
    const inner = t.get("a").?.table.get("b").?.table.get("c").?.table.get("d").?.table.get("e").?.table;
    try expectInt(inner, "f", 2);
    try testing.expectError(error.UnexpectedToken, parse(testing.allocator, "a\n.b=1"));
}

test "raw TOML text rejects controls and malformed UTF-8 in every text position" {
    for ([_][]const u8{
        "a=\"bad\x00\"", "a='bad\x7f'",   "a=\"\"\"a\rb\"\"\"",  "a='''a\rb'''",
        "'key\x01'=1",   "a='''a\x0c'''", "a=\"\"\"a\x0b\"\"\"",
    }) |doc| try testing.expectError(error.InvalidString, parse(testing.allocator, doc));
    for ([_][]const u8{
        "#\x00", "a=1 #\x7f", "[a] #\x01", "a=[1, #\x0c\n2]",
    }) |doc| try testing.expectError(error.UnexpectedToken, parse(testing.allocator, doc));
    for ([_][]const u8{
        "a='\xc3'",                 "a=\"\xc0\xaf\"",             "#\x80", "a=1 #\xf0\x9f", "'\xed\xa0\x80'=1",
        "a='''\xf4\x90\x80\x80'''", "a=\"\"\"\xe2\x28\xa1\"\"\"",
    }) |doc| try testing.expectError(error.InvalidUnicode, parse(testing.allocator, doc));
}

test "raw TOML validation preserves escape values, unicode and legal whitespace" {
    var t = try parse(testing.allocator, "# café\t🐈\r\n\"猫\"=\"\\u0000\\u007F\t€\"\r\na='''\r\n𝄞\r\n猫'''\nb=\"\"\"x\\ \t\r\n \t\r\ny\"\"\"");
    defer freeTable(testing.allocator, &t);
    try expectString(t, "猫", "\x00\x7f\t€");
    try expectString(t, "a", "𝄞\r\n猫");
    try expectString(t, "b", "xy");
}

test "raw TOML validates continuation and frees partial documents on allocation failure" {
    try testing.expectError(error.InvalidEscape, parse(testing.allocator, "a=\"\"\"x\\\ry\"\"\""));
    try testing.expectError(error.InvalidString, parse(testing.allocator, "a=\"\"\"x\\\n\ry\"\"\""));
    const Case = struct {
        fn run(allocator: Allocator) !void {
            var t = try parse(allocator, "a=[\"✓\\u0000🐈\", '€'] # 猫\t\r\n");
            defer freeTable(allocator, &t);
            try testing.expectEqualStrings("✓\x00🐈", t.get("a").?.array[0].string);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}
