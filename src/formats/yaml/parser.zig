const std = @import("std");
const compat = @import("compat");

const Allocator = std.mem.Allocator;

pub const ParseError = error{
    OutOfMemory,
    UnexpectedEof,
    InvalidYaml,
    InvalidEscape,
    InvalidUnicode,
    DuplicateKey,
    AliasDepthExceeded,
};

pub const Value = union(enum) {
    null_val: void,
    boolean: bool,
    integer: i64,
    float: f64,
    string: []const u8,
    sequence: []const Value,
    mapping: Mapping,

    pub fn deinit(self: *const Value, allocator: Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .sequence => |arr| {
                for (arr) |*elem| elem.deinit(allocator);
                allocator.free(arr);
            },
            .mapping => |*m| {
                var it = m.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                var mut: Mapping = m.*;
                mut.deinit(allocator);
            },
            .null_val, .boolean, .integer, .float => {},
        }
    }
};

pub const Mapping = compat.StringArrayHashMap(Value);

pub const ParseOptions = struct {
    /// When true, recognize YAML 1.1-style boolean literals (yes/no/on/off
    /// and case variants) as booleans. Default false (YAML 1.2 behavior).
    /// Beware the "Norway problem": `country: NO` becomes `false`.
    yaml_11_booleans: bool = false,
    /// When true, error on tab characters in indentation columns. YAML
    /// forbids tabs as indentation but the default keeps prior tolerant
    /// behavior.
    strict_indent: bool = false,
};

/// Parse exactly one YAML document. Use parseAll for a stream of documents.
pub fn parse(allocator: Allocator, input: []const u8) ParseError!Value {
    return parseWith(allocator, input, .{});
}

pub fn parseWith(allocator: Allocator, input: []const u8, opts: ParseOptions) ParseError!Value {
    var p = Parser{
        .input = input,
        .pos = 0,
        .allocator = allocator,
        .anchors = .empty,
        .options = opts,
    };
    defer {
        p.clearAnchors();
        p.anchors.deinit(allocator);
    }
    const doc = try p.parseDocument();
    errdefer doc.deinit(allocator);
    while (try p.consumeDocumentEnd()) {}
    if (p.pos != input.len) return error.InvalidYaml;
    return doc;
}

/// Parse multi-document YAML input. Documents are separated by `---`
/// and optionally terminated by `...`.
pub fn parseAll(allocator: Allocator, input: []const u8) ParseError![]Value {
    return parseAllWith(allocator, input, .{});
}

pub fn parseAllWith(allocator: Allocator, input: []const u8, opts: ParseOptions) ParseError![]Value {
    var docs: std.ArrayList(Value) = .empty;
    errdefer {
        for (docs.items) |*v| v.deinit(allocator);
        docs.deinit(allocator);
    }
    var p = Parser{
        .input = input,
        .pos = 0,
        .allocator = allocator,
        .anchors = .empty,
        .options = opts,
    };
    defer {
        p.clearAnchors();
        p.anchors.deinit(allocator);
    }

    while (true) {
        p.skipWhitespaceAndComments();
        if (p.pos >= p.input.len) break;

        if (try p.consumeDocumentEnd()) continue;

        // YAML 1.2 §3.2.2.2: anchors are scoped to the document they appear in.
        p.clearAnchors();
        const doc = try p.parseDocument();
        docs.append(allocator, doc) catch {
            doc.deinit(allocator);
            return error.OutOfMemory;
        };
    }

    return docs.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

const Parser = struct {
    input: []const u8,
    pos: usize,
    allocator: Allocator,
    anchors: compat.StringHashMapUnmanaged(Value) = .empty,
    options: ParseOptions = .{},

    // YAML 1.2 §9.1.2: markers begin at column zero and cannot be
    // followed by non-whitespace. In particular, "---word" is data.
    fn atDocumentMarker(self: *Parser, marker: *const [3]u8) bool {
        if (self.pos != 0 and !isBreak(self.input[self.pos - 1])) return false;
        if (!self.startsWith(marker)) return false;
        const after = self.pos + marker.len;
        return after == self.input.len or isWhitespaceOrBreak(self.input[after]);
    }

    fn consumeDocumentEnd(self: *Parser) ParseError!bool {
        if (!self.atDocumentMarker("...")) return false;
        self.pos += 3;
        self.skipWhitespaceInline();
        if (self.pos < self.input.len and self.input[self.pos] == '#') self.skipToEndOfLine();
        if (self.pos < self.input.len and !isBreak(self.input[self.pos])) return error.InvalidYaml;
        self.skipWhitespaceAndComments();
        return true;
    }

    fn parseDocument(self: *Parser) ParseError!Value {
        self.skipWhitespaceAndComments();
        if (self.atDocumentMarker("---")) {
            self.pos += 3;
            self.skipWhitespaceAndComments();
        }
        if (self.pos == self.input.len or self.atDocumentMarker("---") or self.atDocumentMarker("..."))
            return .null_val;

        const doc = try self.parseNode(self.currentIndent());
        errdefer doc.deinit(self.allocator);
        self.skipWhitespaceAndComments();
        // A parsed root is not necessarily a parsed document. The next
        // non-comment token must be a document boundary or end of input.
        if (self.pos < self.input.len and !self.atDocumentMarker("---") and !self.atDocumentMarker("..."))
            return error.InvalidYaml;
        return doc;
    }

    fn parseNode(self: *Parser, min_indent: i32) ParseError!Value {
        self.skipWhitespaceAndComments();
        if (self.pos >= self.input.len) return .null_val;

        // Handle anchor.
        var anchor_name: ?[]const u8 = null;
        if (self.input[self.pos] == '&') {
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.input.len and !isWhitespaceOrBreak(self.input[self.pos]))
                self.pos += 1;
            anchor_name = self.input[start..self.pos];
            self.skipWhitespaceInline();
        }

        // Handle alias.
        if (self.pos < self.input.len and self.input[self.pos] == '*') {
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.input.len and !isWhitespaceOrBreak(self.input[self.pos]) and
                self.input[self.pos] != ',' and self.input[self.pos] != '}' and self.input[self.pos] != ']')
                self.pos += 1;
            const alias_name = self.input[start..self.pos];
            const val = self.anchors.get(alias_name) orelse return error.InvalidYaml;
            return try self.deepClone(&val, 0);
        }

        // Capture tag.
        var tag: ?[]const u8 = null;
        if (self.pos < self.input.len and self.input[self.pos] == '!') {
            const start = self.pos;
            while (self.pos < self.input.len and !isWhitespaceOrBreak(self.input[self.pos]))
                self.pos += 1;
            tag = self.input[start..self.pos];
            self.skipWhitespaceInline();
        }

        if (self.pos >= self.input.len) return .null_val;

        const c = self.input[self.pos];

        var result: Value = undefined;

        if (c == '{') {
            result = try self.parseFlowMapping();
        } else if (c == '[') {
            result = try self.parseFlowSequence();
        } else if (c == '-' and self.isBlockSequenceIndicator()) {
            result = try self.parseBlockSequence(min_indent);
        } else if (c == '|' or c == '>') {
            result = try self.parseBlockScalar();
        } else if (c == '?' and (self.pos + 1 >= self.input.len or isWhitespaceOrBreak(self.input[self.pos + 1]))) {
            result = try self.parseBlockMapping(min_indent);
        } else if (self.isBlockMappingKeyAt(self.pos)) {
            result = try self.parseBlockMapping(min_indent);
        } else if (c == '"') {
            result = try self.parseDoubleQuotedScalar();
        } else if (c == '\'') {
            result = try self.parseSingleQuotedScalar();
        } else {
            const plain = self.scanPlainScalar();
            // For tag-coerced scalars, preserve the raw bytes for later interpretation.
            if (tag != null) {
                result = .{ .string = self.allocator.dupe(u8, plain) catch return error.OutOfMemory };
            } else {
                result = try self.resolveOwned(plain);
            }
        }

        if (tag) |t| {
            result = try self.applyTag(t, result);
        }

        if (anchor_name) |name| {
            self.saveAnchor(name, result) catch |err| {
                result.deinit(self.allocator);
                return err;
            };
        }

        return result;
    }

    fn clearAnchors(self: *Parser) void {
        var it = self.anchors.valueIterator();
        while (it.next()) |value| value.deinit(self.allocator);
        self.anchors.clearRetainingCapacity();
    }

    fn saveAnchor(self: *Parser, name: []const u8, value: Value) ParseError!void {
        const copy = try self.deepClone(&value, 0);
        errdefer copy.deinit(self.allocator);
        const entry = try self.anchors.getOrPut(self.allocator, name);
        if (entry.found_existing) entry.value_ptr.deinit(self.allocator);
        entry.value_ptr.* = copy;
    }

    fn resolveOwned(self: *Parser, raw: []const u8) ParseError!Value {
        const resolved = resolveScalarTypeWith(raw, .plain, self.options);
        return if (resolved == .string) .{ .string = try self.allocator.dupe(u8, resolved.string) } else resolved;
    }

    fn applyTag(self: *Parser, tag: []const u8, value: Value) ParseError!Value {
        errdefer value.deinit(self.allocator);
        // Recognized YAML core schema tags. Verbatim and unknown tags are
        // ignored (the value is returned as-is).
        const eq = std.mem.eql;

        if (eq(u8, tag, "!!str") or eq(u8, tag, "!!string")) {
            switch (value) {
                .string => return value,
                .null_val => {
                    const empty = self.allocator.alloc(u8, 0) catch return error.OutOfMemory;
                    return .{ .string = empty };
                },
                else => return error.InvalidYaml,
            }
        }
        if (eq(u8, tag, "!!int")) {
            switch (value) {
                .integer => return value,
                .string => |s| {
                    const v = std.fmt.parseInt(i64, s, 10) catch return error.InvalidYaml;
                    self.allocator.free(s);
                    return .{ .integer = v };
                },
                else => return error.InvalidYaml,
            }
        }
        if (eq(u8, tag, "!!float")) {
            switch (value) {
                .float => return value,
                .integer => |i| return .{ .float = @floatFromInt(i) },
                .string => |s| {
                    const v = std.fmt.parseFloat(f64, s) catch return error.InvalidYaml;
                    self.allocator.free(s);
                    return .{ .float = v };
                },
                else => return error.InvalidYaml,
            }
        }
        if (eq(u8, tag, "!!bool")) {
            switch (value) {
                .boolean => return value,
                .string => |s| {
                    const lower_true = eq(u8, s, "true") or eq(u8, s, "True") or eq(u8, s, "TRUE");
                    const lower_false = eq(u8, s, "false") or eq(u8, s, "False") or eq(u8, s, "FALSE");
                    if (!lower_true and !lower_false) return error.InvalidYaml;
                    self.allocator.free(s);
                    return .{ .boolean = lower_true };
                },
                else => return error.InvalidYaml,
            }
        }
        if (eq(u8, tag, "!!null")) {
            switch (value) {
                .null_val => return value,
                .string => |s| {
                    if (s.len == 0 or eq(u8, s, "null") or eq(u8, s, "Null") or
                        eq(u8, s, "NULL") or eq(u8, s, "~"))
                    {
                        self.allocator.free(s);
                        return .null_val;
                    }
                    return error.InvalidYaml;
                },
                else => return error.InvalidYaml,
            }
        }
        if (eq(u8, tag, "!!seq")) {
            return switch (value) {
                .sequence => value,
                else => error.InvalidYaml,
            };
        }
        if (eq(u8, tag, "!!map")) {
            return switch (value) {
                .mapping => value,
                else => error.InvalidYaml,
            };
        }
        return value;
    }

    fn parseBlockMapping(self: *Parser, min_indent: i32) ParseError!Value {
        var map: Mapping = .empty;
        errdefer freeMapping(self.allocator, &map);

        var first = true;
        while (self.pos < self.input.len) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;

            try self.checkNoTabInIndent();
            const indent = self.currentIndent();
            if (indent != min_indent or (!first and !self.atLineContentStart())) break;
            first = false;

            // Document end marker.
            if (self.atDocumentMarker("---") or self.atDocumentMarker("...")) break;

            // Explicit key indicator: `? key\n: value`.
            // Only the simple inline-scalar key form is supported; complex keys
            // (sequences, mappings) following `?` will produce error.InvalidYaml.
            const is_explicit = self.input[self.pos] == '?' and
                (self.pos + 1 >= self.input.len or isWhitespaceOrBreak(self.input[self.pos + 1]));
            if (is_explicit) {
                self.pos += 1;
                self.skipWhitespaceInline();
            }

            // Leave a non-key token for the enclosing parser to validate.
            const key_start = self.pos;
            const key = try self.parseScalarKey();
            var key_owned = true;
            defer if (key_owned) self.allocator.free(key);
            self.skipWhitespaceInline();

            // For explicit keys the `:` may live on the next line at the same indent.
            if (is_explicit and self.pos < self.input.len and
                (self.input[self.pos] == '\n' or self.input[self.pos] == '\r'))
            {
                self.skipLineBreak();
                self.skipWhitespaceAndComments();
                const next_indent = self.currentIndent();
                if (next_indent != indent) {
                    return error.InvalidYaml;
                }
            }

            // Expect ':'.
            if (self.pos >= self.input.len or self.input[self.pos] != ':') {
                if (is_explicit) return error.InvalidYaml;
                self.pos = key_start;
                break;
            }
            self.pos += 1;
            self.skipWhitespaceInline();

            // Parse value.
            var value: Value = undefined;
            if (self.pos < self.input.len and (self.input[self.pos] == '\n' or self.input[self.pos] == '\r')) {
                // Value is on the next line(s).
                self.skipLineBreak();
                self.skipWhitespaceAndComments();
                if (self.pos < self.input.len) {
                    const val_indent = self.currentIndent();
                    if (val_indent > indent or (val_indent == indent and self.isBlockSequenceIndicator())) {
                        value = try self.parseNode(val_indent);
                    } else {
                        value = .null_val;
                    }
                } else {
                    value = .null_val;
                }
            } else if (self.pos >= self.input.len) {
                value = .null_val;
            } else {
                value = try self.parseInlineValue();
            }

            var value_owned = true;
            errdefer if (value_owned) value.deinit(self.allocator);

            // Handle merge key.
            if (std.mem.eql(u8, key, "<<")) {
                if (value == .mapping) {
                    var it = value.mapping.iterator();
                    while (it.next()) |entry| {
                        if (!map.contains(entry.key_ptr.*)) {
                            const key_copy = try self.allocator.dupe(u8, entry.key_ptr.*);
                            errdefer self.allocator.free(key_copy);
                            const clone = try self.deepClone(entry.value_ptr, 0);
                            errdefer clone.deinit(self.allocator);
                            try map.put(self.allocator, key_copy, clone);
                        }
                    }
                    value.deinit(self.allocator);
                    continue;
                }
            }

            const gop = map.getOrPut(self.allocator, key) catch return error.OutOfMemory;
            if (gop.found_existing) {
                gop.value_ptr.deinit(self.allocator);
                gop.value_ptr.* = value;
                value_owned = false;
            } else {
                gop.key_ptr.* = key;
                key_owned = false;
                gop.value_ptr.* = value;
                value_owned = false;
            }
        }

        return .{ .mapping = map };
    }

    fn parseBlockSequence(self: *Parser, min_indent: i32) ParseError!Value {
        var items: std.ArrayList(Value) = .empty;
        errdefer {
            for (items.items) |*v| v.deinit(self.allocator);
            items.deinit(self.allocator);
        }

        var first = true;
        while (self.pos < self.input.len) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;

            try self.checkNoTabInIndent();
            const indent = self.currentIndent();
            if (indent != min_indent or (!first and !self.atLineContentStart())) break;
            first = false;

            if (self.input[self.pos] != '-' or !self.isBlockSequenceIndicator()) break;

            self.pos += 1; // skip '-'
            self.skipWhitespaceInline();

            // Column of content after "- ".
            const content_col = self.columnOf(self.pos);

            var value: Value = undefined;
            if (self.pos < self.input.len and (self.input[self.pos] == '\n' or self.input[self.pos] == '\r')) {
                self.skipLineBreak();
                self.skipWhitespaceAndComments();
                if (self.pos < self.input.len) {
                    const val_indent = self.currentIndent();
                    if (val_indent > indent) {
                        value = try self.parseNode(val_indent);
                    } else {
                        value = .null_val;
                    }
                } else {
                    value = .null_val;
                }
            } else if (self.pos >= self.input.len) {
                value = .null_val;
            } else {
                // Inline content after "- ": check if it's a mapping key.
                value = try self.parseSequenceItemValue(content_col);
            }

            items.append(self.allocator, value) catch {
                value.deinit(self.allocator);
                return error.OutOfMemory;
            };
        }

        return .{ .sequence = items.toOwnedSlice(self.allocator) catch return error.OutOfMemory };
    }

    fn parseInlineValue(self: *Parser) ParseError!Value {
        if (self.pos >= self.input.len) return .null_val;

        // Capture tag.
        var tag: ?[]const u8 = null;
        if (self.input[self.pos] == '!') {
            const tag_start = self.pos;
            while (self.pos < self.input.len and !isWhitespaceOrBreak(self.input[self.pos]))
                self.pos += 1;
            tag = self.input[tag_start..self.pos];
            self.skipWhitespaceInline();
            if (self.pos >= self.input.len) {
                if (tag) |t| return self.applyTag(t, .null_val);
                return .null_val;
            }
        }

        const c = self.input[self.pos];

        var result: Value = undefined;
        if (c == '{') {
            result = try self.parseFlowMapping();
        } else if (c == '[') {
            result = try self.parseFlowSequence();
        } else if (c == '"') {
            result = try self.parseDoubleQuotedScalar();
        } else if (c == '\'') {
            result = try self.parseSingleQuotedScalar();
        } else if (c == '|' or c == '>') {
            result = try self.parseBlockScalar();
        } else if (c == '&') {
            // Handle anchor in inline value.
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.input.len and !isWhitespaceOrBreak(self.input[self.pos]))
                self.pos += 1;
            const anchor_name = self.input[start..self.pos];
            self.skipWhitespaceInline();
            const val = try self.parseInlineValue();
            self.saveAnchor(anchor_name, val) catch |err| {
                val.deinit(self.allocator);
                return err;
            };
            return val;
        } else if (c == '*') {
            // Handle alias.
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.input.len and !isWhitespaceOrBreak(self.input[self.pos]) and
                self.input[self.pos] != ',' and self.input[self.pos] != '}' and self.input[self.pos] != ']')
                self.pos += 1;
            const alias_name = self.input[start..self.pos];
            const val = self.anchors.get(alias_name) orelse return error.InvalidYaml;
            return try self.deepClone(&val, 0);
        } else {
            const plain = self.scanPlainScalar();
            self.skipToEndOfLine();
            if (tag != null) {
                result = .{ .string = self.allocator.dupe(u8, plain) catch return error.OutOfMemory };
            } else {
                result = try self.resolveOwned(plain);
            }
        }

        if (tag) |t| return try self.applyTag(t, result);
        return result;
    }

    /// Consume separators between entries, or the matching closing indicator.
    /// A comma can follow the last entry, but cannot stand for an empty entry.
    fn nextFlowEntry(self: *Parser, close: u8, first: bool) ParseError!bool {
        self.skipWhitespaceAndComments();
        if (self.pos == self.input.len) return error.UnexpectedEof;
        if (!first and self.input[self.pos] != close) {
            if (self.input[self.pos] != ',') return error.InvalidYaml;
            self.pos += 1;
            self.skipWhitespaceAndComments();
            if (self.pos == self.input.len) return error.UnexpectedEof;
        }
        const ch = self.input[self.pos];
        if (ch == close) {
            self.pos += 1;
            return false;
        }
        if (ch == ',' or ch == ']' or ch == '}') return error.InvalidYaml;
        return true;
    }

    fn parseFlowMapping(self: *Parser) ParseError!Value {
        self.pos += 1; // skip '{'
        var map: Mapping = .empty;
        errdefer freeMapping(self.allocator, &map);

        while (try self.nextFlowEntry('}', map.count() == 0)) {
            const key = try self.parseFlowKey();
            var key_owned = true;
            defer if (key_owned) self.allocator.free(key);
            self.skipWhitespaceAndComments();

            if (self.pos >= self.input.len or self.input[self.pos] != ':')
                return error.InvalidYaml;
            self.pos += 1;
            self.skipWhitespaceAndComments();

            const value = try self.parseFlowValue();
            var value_owned = true;
            errdefer if (value_owned) value.deinit(self.allocator);

            const gop = map.getOrPut(self.allocator, key) catch return error.OutOfMemory;
            if (gop.found_existing) {
                gop.value_ptr.deinit(self.allocator);
                gop.value_ptr.* = value;
                value_owned = false;
            } else {
                gop.key_ptr.* = key;
                key_owned = false;
                gop.value_ptr.* = value;
                value_owned = false;
            }
        }

        return .{ .mapping = map };
    }

    fn parseFlowSequence(self: *Parser) ParseError!Value {
        self.pos += 1; // skip '['
        var items: std.ArrayList(Value) = .empty;
        errdefer {
            for (items.items) |*v| v.deinit(self.allocator);
            items.deinit(self.allocator);
        }

        while (try self.nextFlowEntry(']', items.items.len == 0)) {
            const before = self.pos;
            const val = try self.parseFlowEntry();
            // `parseFlowValue` stops without consuming anything when it meets a
            // byte it does not start a value with, so an entry that made no
            // progress would spin here forever, appending as it went.
            if (self.pos == before) {
                val.deinit(self.allocator);
                return error.InvalidYaml;
            }
            items.append(self.allocator, val) catch {
                val.deinit(self.allocator);
                return error.OutOfMemory;
            };
        }

        return .{ .sequence = items.toOwnedSlice(self.allocator) catch return error.OutOfMemory };
    }

    /// One entry of a flow sequence. YAML 1.2 §7.4 lets an entry be a single
    /// `key: value` pair, which denotes a one-entry mapping: `[a: 1]` is
    /// `[{a: 1}]`. A key this `Value` cannot hold, such as `[[a,b]]: c`, is an
    /// error rather than a silent empty key.
    fn parseFlowEntry(self: *Parser) ParseError!Value {
        const start = self.pos;
        const val = try self.parseFlowValue();
        self.skipWhitespaceAndComments();
        if (self.pos >= self.input.len or self.input[self.pos] != ':') return val;
        if (self.pos + 1 < self.input.len and !isFlowPairColon(self.input[self.pos + 1])) return val;

        // It is a pair, so re-read the same text as a key.
        val.deinit(self.allocator);
        self.pos = start;
        const key = try self.parseFlowKey();
        var key_owned = true;
        defer if (key_owned) self.allocator.free(key);
        self.skipWhitespaceAndComments();
        if (self.pos >= self.input.len or self.input[self.pos] != ':') return error.InvalidYaml;
        self.pos += 1;
        self.skipWhitespaceAndComments();

        const value = try self.parseFlowValue();
        var value_owned = true;
        errdefer if (value_owned) value.deinit(self.allocator);

        var map: Mapping = .empty;
        errdefer freeMapping(self.allocator, &map);
        const gop = map.getOrPut(self.allocator, key) catch return error.OutOfMemory;
        gop.key_ptr.* = key;
        key_owned = false;
        gop.value_ptr.* = value;
        value_owned = false;
        return .{ .mapping = map };
    }

    fn isFlowPairColon(next: u8) bool {
        return next == ' ' or next == '\t' or next == ',' or next == ']' or
            next == '}' or next == '\n' or next == '\r';
    }

    fn parseFlowKey(self: *Parser) ParseError![]const u8 {
        if (self.pos >= self.input.len) return error.UnexpectedEof;
        if (self.input[self.pos] == '"') {
            const sv = try self.parseDoubleQuotedScalar();
            if (sv != .string) return error.InvalidYaml;
            return sv.string;
        }
        if (self.input[self.pos] == '\'') {
            const sv = try self.parseSingleQuotedScalar();
            if (sv != .string) return error.InvalidYaml;
            return sv.string;
        }
        // Plain key.
        const start = self.pos;
        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == ':' or ch == ',' or ch == '}' or ch == ']' or ch == '{' or ch == '[' or ch == '\n' or ch == '\r') break;
            self.pos += 1;
        }
        const raw = compat.trimEnd(u8, self.input[start..self.pos], " \t");
        return self.allocator.dupe(u8, raw) catch return error.OutOfMemory;
    }

    fn parseFlowValue(self: *Parser) ParseError!Value {
        if (self.pos >= self.input.len) return .null_val;
        const c = self.input[self.pos];
        if (c == '{') return self.parseFlowMapping();
        if (c == '[') return self.parseFlowSequence();
        if (c == '"') return self.parseDoubleQuotedScalar();
        if (c == '\'') return self.parseSingleQuotedScalar();

        // Handle alias in flow context.
        if (c == '*') {
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.input.len and !isWhitespaceOrBreak(self.input[self.pos]) and
                self.input[self.pos] != ',' and self.input[self.pos] != '}' and self.input[self.pos] != ']')
                self.pos += 1;
            const alias_name = self.input[start..self.pos];
            const val = self.anchors.get(alias_name) orelse return error.InvalidYaml;
            return try self.deepClone(&val, 0);
        }

        // Plain scalar in flow context.
        const start = self.pos;
        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == ',' or ch == '}' or ch == ']' or ch == '\n' or ch == '\r') break;
            // Colon followed by space/flow indicator in flow context.
            if (ch == ':' and self.pos + 1 < self.input.len) {
                const n = self.input[self.pos + 1];
                if (n == ' ' or n == ',' or n == '}' or n == ']') break;
            }
            self.pos += 1;
        }
        const raw = compat.trimEnd(u8, self.input[start..self.pos], " \t");
        return try self.resolveOwned(raw);
    }

    fn parseDoubleQuotedScalar(self: *Parser) ParseError!Value {
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == '"') {
                self.pos += 1;
                return .{ .string = out.toOwnedSlice(self.allocator) catch return error.OutOfMemory };
            }
            if (ch == '\\') {
                self.pos += 1;
                if (self.pos >= self.input.len) return error.UnexpectedEof;
                try self.parseEscape(&out);
            } else {
                out.append(self.allocator, ch) catch return error.OutOfMemory;
                self.pos += 1;
            }
        }
        return error.UnexpectedEof;
    }

    fn parseSingleQuotedScalar(self: *Parser) ParseError!Value {
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == '\'') {
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '\'') {
                    out.append(self.allocator, '\'') catch return error.OutOfMemory;
                    self.pos += 2;
                    continue;
                }
                self.pos += 1;
                return .{ .string = out.toOwnedSlice(self.allocator) catch return error.OutOfMemory };
            }
            out.append(self.allocator, ch) catch return error.OutOfMemory;
            self.pos += 1;
        }
        return error.UnexpectedEof;
    }

    fn parseBlockScalar(self: *Parser) ParseError!Value {
        const is_literal = self.input[self.pos] == '|';
        self.pos += 1;

        var chomp: enum { clip, strip, keep } = .clip;
        var explicit_indent: ?u32 = null;

        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == '-') {
                chomp = .strip;
                self.pos += 1;
            } else if (ch == '+') {
                chomp = .keep;
                self.pos += 1;
            } else if (ch >= '1' and ch <= '9') {
                explicit_indent = ch - '0';
                self.pos += 1;
            } else {
                break;
            }
        }
        self.skipToEndOfLine();
        self.skipLineBreak();

        // Detect content indent.
        var content_indent: usize = 0;
        if (explicit_indent) |ei| {
            content_indent = ei;
        } else {
            const saved = self.pos;
            // Skip empty lines.
            while (self.pos < self.input.len) {
                var spaces: usize = 0;
                while (self.pos < self.input.len and self.input[self.pos] == ' ') {
                    self.pos += 1;
                    spaces += 1;
                }
                if (self.pos < self.input.len and self.input[self.pos] != '\n' and self.input[self.pos] != '\r') {
                    content_indent = spaces;
                    break;
                }
                if (self.pos < self.input.len) self.skipLineBreak();
            }
            self.pos = saved;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        var pending_breaks: u32 = 0;
        var prev_was_more_indented = false;
        var first = true;

        while (self.pos < self.input.len) {
            // An empty block scalar has no content from which to infer its
            // indentation. A real marker still belongs to the document stream.
            if (self.atDocumentMarker("---") or self.atDocumentMarker("...")) break;
            var line_spaces: usize = 0;
            const line_start = self.pos;
            while (self.pos < self.input.len and self.input[self.pos] == ' ') {
                self.pos += 1;
                line_spaces += 1;
            }

            // Blank line (empty or whitespace-only).
            if (self.pos >= self.input.len or self.input[self.pos] == '\n' or self.input[self.pos] == '\r') {
                pending_breaks += 1;
                if (self.pos < self.input.len) self.skipLineBreak();
                continue;
            }

            if (line_spaces < content_indent) {
                self.pos = line_start;
                break;
            }

            const is_more_indented = line_spaces > content_indent;

            if (!first) {
                if (is_literal) {
                    for (0..pending_breaks) |_| out.append(self.allocator, '\n') catch return error.OutOfMemory;
                } else if (prev_was_more_indented or is_more_indented or pending_breaks > 1) {
                    const breaks: u32 = if (pending_breaks > 1) pending_breaks - 1 else pending_breaks;
                    for (0..breaks) |_| out.append(self.allocator, '\n') catch return error.OutOfMemory;
                } else {
                    out.append(self.allocator, ' ') catch return error.OutOfMemory;
                }
            }
            first = false;
            pending_breaks = 0;

            const extra = line_spaces - content_indent;
            for (0..extra) |_| out.append(self.allocator, ' ') catch return error.OutOfMemory;

            while (self.pos < self.input.len and self.input[self.pos] != '\n' and self.input[self.pos] != '\r') {
                out.append(self.allocator, self.input[self.pos]) catch return error.OutOfMemory;
                self.pos += 1;
            }

            if (self.pos < self.input.len) {
                pending_breaks = 1;
                self.skipLineBreak();
            }

            prev_was_more_indented = is_more_indented;
        }

        // A scalar containing only blank lines retains them only with '+'.
        if (!first or chomp == .keep) {
            for (0..pending_breaks) |_| out.append(self.allocator, '\n') catch return error.OutOfMemory;
        }

        var result = out.toOwnedSlice(self.allocator) catch return error.OutOfMemory;

        switch (chomp) {
            .strip => {
                var len = result.len;
                while (len > 0 and result[len - 1] == '\n') len -= 1;
                if (len != result.len) {
                    const trimmed = self.allocator.alloc(u8, len) catch {
                        self.allocator.free(result);
                        return error.OutOfMemory;
                    };
                    @memcpy(trimmed, result[0..len]);
                    self.allocator.free(result);
                    result = trimmed;
                }
            },
            .clip => {
                var len = result.len;
                while (len > 0 and result[len - 1] == '\n') len -= 1;
                if (len < result.len) {
                    const trimmed = self.allocator.alloc(u8, len + 1) catch {
                        self.allocator.free(result);
                        return error.OutOfMemory;
                    };
                    @memcpy(trimmed[0..len], result[0..len]);
                    trimmed[len] = '\n';
                    self.allocator.free(result);
                    result = trimmed;
                }
            },
            .keep => {},
        }

        return .{ .string = result };
    }

    fn parseScalarKey(self: *Parser) ParseError![]const u8 {
        if (self.pos >= self.input.len) return error.UnexpectedEof;
        if (self.input[self.pos] == '"') {
            const v = try self.parseDoubleQuotedScalar();
            if (v != .string) return error.InvalidYaml;
            return v.string;
        }
        if (self.input[self.pos] == '\'') {
            const v = try self.parseSingleQuotedScalar();
            if (v != .string) return error.InvalidYaml;
            return v.string;
        }
        // Plain scalar key.
        const start = self.pos;
        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == ':' and (self.pos + 1 >= self.input.len or isWhitespaceOrBreak(self.input[self.pos + 1]))) break;
            if (ch == '\n' or ch == '\r') break;
            self.pos += 1;
        }
        const raw = compat.trimEnd(u8, self.input[start..self.pos], " \t");
        return self.allocator.dupe(u8, raw) catch return error.OutOfMemory;
    }

    fn scanPlainScalar(self: *Parser) []const u8 {
        const start = self.pos;
        var end = self.pos;
        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == ':' and self.pos + 1 < self.input.len and
                (self.input[self.pos + 1] == ' ' or isBreak(self.input[self.pos + 1])))
                break;
            if (ch == ':' and self.pos + 1 >= self.input.len) break;
            if (ch == '#' and self.pos > start and self.input[self.pos - 1] == ' ') break;
            if (ch == '\n' or ch == '\r') break;
            self.pos += 1;
            if (ch != ' ' and ch != '\t') end = self.pos;
        }
        return self.input[start..end];
    }

    fn parseEscape(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        const ch = self.input[self.pos];
        self.pos += 1;
        switch (ch) {
            '0' => out.append(self.allocator, 0) catch return error.OutOfMemory,
            'a' => out.append(self.allocator, 0x07) catch return error.OutOfMemory,
            'b' => out.append(self.allocator, 0x08) catch return error.OutOfMemory,
            't', '\t' => out.append(self.allocator, '\t') catch return error.OutOfMemory,
            'n' => out.append(self.allocator, '\n') catch return error.OutOfMemory,
            'v' => out.append(self.allocator, 0x0b) catch return error.OutOfMemory,
            'f' => out.append(self.allocator, 0x0c) catch return error.OutOfMemory,
            'r' => out.append(self.allocator, '\r') catch return error.OutOfMemory,
            'e' => out.append(self.allocator, 0x1b) catch return error.OutOfMemory,
            ' ' => out.append(self.allocator, ' ') catch return error.OutOfMemory,
            '"' => out.append(self.allocator, '"') catch return error.OutOfMemory,
            '/' => out.append(self.allocator, '/') catch return error.OutOfMemory,
            '\\' => out.append(self.allocator, '\\') catch return error.OutOfMemory,
            'x' => try self.parseUnicodeEscape(out, 2),
            'u' => try self.parseUnicodeEscape(out, 4),
            'U' => try self.parseUnicodeEscape(out, 8),
            '\n', '\r' => {
                // Escaped line break.
                if (ch == '\r' and self.pos < self.input.len and self.input[self.pos] == '\n')
                    self.pos += 1;
            },
            else => return error.InvalidEscape,
        }
    }

    fn parseUnicodeEscape(self: *Parser, out: *std.ArrayList(u8), comptime len: u8) ParseError!void {
        if (self.pos + len > self.input.len) return error.UnexpectedEof;
        var cp: u21 = 0;
        for (0..len) |_| {
            const d = hexDigit(self.input[self.pos]) orelse return error.InvalidUnicode;
            cp = cp * 16 + d;
            self.pos += 1;
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidUnicode;
        out.appendSlice(self.allocator, buf[0..n]) catch return error.OutOfMemory;
    }

    fn deepClone(self: *Parser, val: *const Value, depth: usize) ParseError!Value {
        if (depth > 64) return error.AliasDepthExceeded;
        return switch (val.*) {
            .null_val => .null_val,
            .boolean => |b| .{ .boolean = b },
            .integer => |i| .{ .integer = i },
            .float => |f| .{ .float = f },
            .string => |s| .{ .string = self.allocator.dupe(u8, s) catch return error.OutOfMemory },
            .sequence => |arr| {
                var items = self.allocator.alloc(Value, arr.len) catch return error.OutOfMemory;
                var initialized: usize = 0;
                errdefer {
                    for (items[0..initialized]) |v| v.deinit(self.allocator);
                    self.allocator.free(items);
                }
                for (arr, 0..) |*elem, i| {
                    items[i] = try self.deepClone(elem, depth + 1);
                    initialized += 1;
                }
                return .{ .sequence = items };
            },
            .mapping => |*m| {
                var map: Mapping = .empty;
                errdefer freeMapping(self.allocator, &map);
                var it = m.iterator();
                while (it.next()) |entry| {
                    const k = self.allocator.dupe(u8, entry.key_ptr.*) catch return error.OutOfMemory;
                    errdefer self.allocator.free(k);
                    const v = try self.deepClone(entry.value_ptr, depth + 1);
                    errdefer v.deinit(self.allocator);
                    map.put(self.allocator, k, v) catch return error.OutOfMemory;
                }
                return .{ .mapping = map };
            },
        };
    }

    fn skipWhitespaceAndComments(self: *Parser) void {
        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == ' ' or ch == '\t') {
                self.pos += 1;
            } else if (ch == '\n' or ch == '\r') {
                self.skipLineBreak();
            } else if (ch == '#') {
                while (self.pos < self.input.len and self.input[self.pos] != '\n' and self.input[self.pos] != '\r')
                    self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn skipWhitespaceInline(self: *Parser) void {
        while (self.pos < self.input.len and (self.input[self.pos] == ' ' or self.input[self.pos] == '\t'))
            self.pos += 1;
    }

    fn skipToEndOfLine(self: *Parser) void {
        while (self.pos < self.input.len and self.input[self.pos] != '\n' and self.input[self.pos] != '\r')
            self.pos += 1;
    }

    fn skipLineBreak(self: *Parser) void {
        if (self.pos < self.input.len and self.input[self.pos] == '\r')
            self.pos += 1;
        if (self.pos < self.input.len and self.input[self.pos] == '\n')
            self.pos += 1;
    }

    fn currentIndent(self: *Parser) i32 {
        // Find the start of the current line and count spaces.
        var line_start = self.pos;
        while (line_start > 0 and self.input[line_start - 1] != '\n' and self.input[line_start - 1] != '\r')
            line_start -= 1;
        var indent: i32 = 0;
        var p = line_start;
        while (p < self.input.len and self.input[p] == ' ') {
            p += 1;
            indent += 1;
        }
        return indent;
    }

    fn checkNoTabInIndent(self: *Parser) ParseError!void {
        if (!self.options.strict_indent) return;
        var line_start = self.pos;
        while (line_start > 0 and self.input[line_start - 1] != '\n' and self.input[line_start - 1] != '\r')
            line_start -= 1;
        var p = line_start;
        var saw_tab = false;
        while (p < self.input.len and (self.input[p] == ' ' or self.input[p] == '\t')) {
            if (self.input[p] == '\t') saw_tab = true;
            p += 1;
        }
        if (saw_tab and p < self.input.len and self.input[p] != '\n' and self.input[p] != '\r')
            return error.InvalidYaml;
    }

    fn atLineContentStart(self: *Parser) bool {
        var i = self.pos;
        while (i > 0 and (self.input[i - 1] == ' ' or self.input[i - 1] == '\t')) i -= 1;
        return i == 0 or isBreak(self.input[i - 1]);
    }

    fn columnOf(self: *Parser, pos: usize) i32 {
        var line_start = pos;
        while (line_start > 0 and self.input[line_start - 1] != '\n' and self.input[line_start - 1] != '\r')
            line_start -= 1;
        return @intCast(pos - line_start);
    }

    /// Parse the inline value after "- " in a block sequence.
    /// Detects mapping keys (e.g., "- name: a\n  val: 1") and handles them
    /// as block mappings with `content_col` as the indent level.
    fn parseSequenceItemValue(self: *Parser, content_col: i32) ParseError!Value {
        if (self.pos >= self.input.len) return .null_val;

        const c = self.input[self.pos];
        if (c == '{') return self.parseFlowMapping();
        if (c == '[') return self.parseFlowSequence();
        if (c == '|' or c == '>') return self.parseBlockScalar();

        if (self.isBlockMappingKeyAt(self.pos)) {
            // Mapping key detected. Rewind and parse as block mapping using
            // content_col so continuation lines at the same column are included.
            return self.parseBlockMappingAtCol(content_col);
        }

        if (c == '"') return self.parseDoubleQuotedScalar();
        if (c == '\'') return self.parseSingleQuotedScalar();

        const plain = self.scanPlainScalar();
        self.skipToEndOfLine();
        return try self.resolveOwned(plain);
    }

    fn isBlockMappingKeyAt(self: *Parser, start: usize) bool {
        var p = self.peekScalarKeyEnd(start) orelse return false;
        while (p < self.input.len and (self.input[p] == ' ' or self.input[p] == '\t'))
            p += 1;
        return p < self.input.len and self.input[p] == ':' and
            (p + 1 >= self.input.len or isWhitespaceOrBreak(self.input[p + 1]));
    }

    fn peekScalarKeyEnd(self: *Parser, start: usize) ?usize {
        if (start >= self.input.len) return null;
        return switch (self.input[start]) {
            '"' => self.peekDoubleQuotedScalarEnd(start),
            '\'' => self.peekSingleQuotedScalarEnd(start),
            '|', '>' => null,
            else => self.peekPlainScalarEnd(start),
        };
    }

    fn peekPlainScalarEnd(self: *Parser, start: usize) ?usize {
        var p = start;
        while (p < self.input.len) {
            const ch = self.input[p];
            if (ch == ':' and p + 1 < self.input.len and
                (self.input[p + 1] == ' ' or isBreak(self.input[p + 1])))
                break;
            if (ch == ':' and p + 1 >= self.input.len) break;
            if (ch == '#' and p > start and self.input[p - 1] == ' ') break;
            if (ch == '\n' or ch == '\r') break;
            p += 1;
        }
        return p;
    }

    fn peekDoubleQuotedScalarEnd(self: *Parser, start: usize) ?usize {
        var p = start + 1;
        while (p < self.input.len) {
            const ch = self.input[p];
            if (ch == '"') return p + 1;
            if (ch == '\\') {
                p += 1;
                if (p >= self.input.len) return null;
            }
            p += 1;
        }
        return null;
    }

    fn peekSingleQuotedScalarEnd(self: *Parser, start: usize) ?usize {
        var p = start + 1;
        while (p < self.input.len) {
            if (self.input[p] == '\'') {
                if (p + 1 < self.input.len and self.input[p + 1] == '\'') {
                    p += 2;
                    continue;
                }
                return p + 1;
            }
            p += 1;
        }
        return null;
    }

    /// Block mapping parser that uses a column check instead of currentIndent().
    /// Needed for sequence-inline mappings where the first key is on the same
    /// line as "- " and currentIndent() returns the line indent, not content column.
    fn parseBlockMappingAtCol(self: *Parser, content_col: i32) ParseError!Value {
        var map: Mapping = .empty;
        errdefer freeMapping(self.allocator, &map);

        var first = true;
        while (self.pos < self.input.len) {
            if (!first) {
                self.skipWhitespaceAndComments();
            }
            first = false;
            if (self.pos >= self.input.len) break;

            // On first iteration, skip currentIndent check (we're mid-line).
            const col = self.columnOf(self.pos);
            if (col < content_col) break;
            if (col > content_col) break; // sub-indent belongs to the previous value

            if (self.atDocumentMarker("---") or self.atDocumentMarker("...")) break;
            // Stop at sequence indicators at this or lesser indent.
            if (self.input[self.pos] == '-' and self.isBlockSequenceIndicator()) break;

            const key_start = self.pos;
            const key = try self.parseScalarKey();
            var key_owned = true;
            defer if (key_owned) self.allocator.free(key);
            self.skipWhitespaceInline();

            if (self.pos >= self.input.len or self.input[self.pos] != ':') {
                self.pos = key_start;
                break;
            }
            self.pos += 1;
            self.skipWhitespaceInline();

            var value: Value = undefined;
            if (self.pos < self.input.len and (self.input[self.pos] == '\n' or self.input[self.pos] == '\r')) {
                self.skipLineBreak();
                self.skipWhitespaceAndComments();
                if (self.pos < self.input.len) {
                    const val_indent = self.currentIndent();
                    if (val_indent > content_col or (val_indent == content_col and self.isBlockSequenceIndicator())) {
                        value = try self.parseNode(val_indent);
                    } else {
                        value = .null_val;
                    }
                } else {
                    value = .null_val;
                }
            } else if (self.pos >= self.input.len) {
                value = .null_val;
            } else {
                value = try self.parseInlineValue();
            }

            var value_owned = true;
            errdefer if (value_owned) value.deinit(self.allocator);

            // Handle merge key.
            if (std.mem.eql(u8, key, "<<")) {
                if (value == .mapping) {
                    var it = value.mapping.iterator();
                    while (it.next()) |entry| {
                        if (!map.contains(entry.key_ptr.*)) {
                            const key_copy = try self.allocator.dupe(u8, entry.key_ptr.*);
                            errdefer self.allocator.free(key_copy);
                            const clone = try self.deepClone(entry.value_ptr, 0);
                            errdefer clone.deinit(self.allocator);
                            try map.put(self.allocator, key_copy, clone);
                        }
                    }
                    value.deinit(self.allocator);
                    continue;
                }
            }

            const gop = map.getOrPut(self.allocator, key) catch return error.OutOfMemory;
            if (gop.found_existing) {
                gop.value_ptr.deinit(self.allocator);
                gop.value_ptr.* = value;
                value_owned = false;
            } else {
                gop.key_ptr.* = key;
                key_owned = false;
                gop.value_ptr.* = value;
                value_owned = false;
            }
        }

        return .{ .mapping = map };
    }

    fn isBlockSequenceIndicator(self: *Parser) bool {
        if (self.input[self.pos] != '-') return false;
        if (self.pos + 1 >= self.input.len) return true;
        return isWhitespaceOrBreak(self.input[self.pos + 1]);
    }

    fn startsWith(self: *Parser, prefix: []const u8) bool {
        if (self.pos + prefix.len > self.input.len) return false;
        return std.mem.eql(u8, self.input[self.pos..][0..prefix.len], prefix);
    }
};

/// Resolve YAML Core Schema types from a plain scalar.
fn eqlIgnoreCaseAscii(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ac, bc| {
        const al = if (ac >= 'A' and ac <= 'Z') ac + 32 else ac;
        const bl = if (bc >= 'A' and bc <= 'Z') bc + 32 else bc;
        if (al != bl) return false;
    }
    return true;
}

pub fn resolveScalarType(raw: []const u8, style: @import("scanner.zig").ScalarStyle) Value {
    return resolveScalarTypeWith(raw, style, .{});
}

pub fn resolveScalarTypeWith(raw: []const u8, style: @import("scanner.zig").ScalarStyle, opts: ParseOptions) Value {
    // Quoted scalars are always strings.
    if (style == .single_quoted or style == .double_quoted or style == .literal or style == .folded) {
        return .{ .string = raw };
    }

    if (raw.len == 0) return .null_val;

    // Null.
    if (std.mem.eql(u8, raw, "null") or std.mem.eql(u8, raw, "Null") or
        std.mem.eql(u8, raw, "NULL") or std.mem.eql(u8, raw, "~"))
        return .null_val;

    // Boolean.
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "True") or std.mem.eql(u8, raw, "TRUE"))
        return .{ .boolean = true };
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "False") or std.mem.eql(u8, raw, "FALSE"))
        return .{ .boolean = false };

    if (opts.yaml_11_booleans) {
        if (eqlIgnoreCaseAscii(raw, "yes") or eqlIgnoreCaseAscii(raw, "y") or
            eqlIgnoreCaseAscii(raw, "on")) return .{ .boolean = true };
        if (eqlIgnoreCaseAscii(raw, "no") or eqlIgnoreCaseAscii(raw, "n") or
            eqlIgnoreCaseAscii(raw, "off")) return .{ .boolean = false };
    }

    // Float specials.
    if (std.mem.eql(u8, raw, ".inf") or std.mem.eql(u8, raw, ".Inf") or std.mem.eql(u8, raw, ".INF"))
        return .{ .float = std.math.inf(f64) };
    if (std.mem.eql(u8, raw, "-.inf") or std.mem.eql(u8, raw, "-.Inf") or std.mem.eql(u8, raw, "-.INF"))
        return .{ .float = -std.math.inf(f64) };
    if (std.mem.eql(u8, raw, ".nan") or std.mem.eql(u8, raw, ".NaN") or std.mem.eql(u8, raw, ".NAN"))
        return .{ .float = std.math.nan(f64) };

    // Integer with hex/octal prefix.
    if (raw.len > 2) {
        const has_sign = raw[0] == '+' or raw[0] == '-';
        const prefix_start: usize = if (has_sign) 1 else 0;
        if (prefix_start + 2 <= raw.len and raw[prefix_start] == '0') {
            const p = raw[prefix_start + 1];
            if (p == 'x' or p == 'X') {
                if (std.fmt.parseInt(i64, raw, 0) catch null) |v| return .{ .integer = v };
            }
            if (p == 'o' or p == 'O') {
                if (std.fmt.parseInt(i64, raw, 0) catch null) |v| return .{ .integer = v };
            }
        }
    }

    // Integer (decimal).
    if (std.fmt.parseInt(i64, raw, 10) catch null) |v| return .{ .integer = v };

    // Float.
    if (std.fmt.parseFloat(f64, raw) catch null) |v| {
        // Only accept if it has a decimal point or exponent, to avoid int-like strings.
        for (raw) |ch| {
            if (ch == '.' or ch == 'e' or ch == 'E') return .{ .float = v };
        }
    }

    return .{ .string = raw };
}

fn freeMapping(allocator: Allocator, map: *Mapping) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit(allocator);
    }
    map.deinit(allocator);
}

fn isWhitespaceOrBreak(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isBreak(c: u8) bool {
    return c == '\n' or c == '\r';
}

fn hexDigit(c: u8) ?u21 {
    if (c >= '0' and c <= '9') return @intCast(c - '0');
    if (c >= 'a' and c <= 'f') return @intCast(c - 'a' + 10);
    if (c >= 'A' and c <= 'F') return @intCast(c - 'A' + 10);
    return null;
}

const testing = std.testing;

test "parse flat mapping" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "x: 10\ny: 20\n");
    try testing.expectEqual(@as(i64, 10), val.mapping.get("x").?.integer);
    try testing.expectEqual(@as(i64, 20), val.mapping.get("y").?.integer);
}

test "parse string values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "name: hello world\n");
    try testing.expectEqualStrings("hello world", val.mapping.get("name").?.string);
}

test "parse booleans" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "a: true\nb: false\nc: True\n");
    try testing.expectEqual(true, val.mapping.get("a").?.boolean);
    try testing.expectEqual(false, val.mapping.get("b").?.boolean);
    try testing.expectEqual(true, val.mapping.get("c").?.boolean);
}

test "parse null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "a: null\nb: ~\nc:\n");
    try testing.expectEqual(Value.null_val, val.mapping.get("a").?);
    try testing.expectEqual(Value.null_val, val.mapping.get("b").?);
    try testing.expectEqual(Value.null_val, val.mapping.get("c").?);
}

test "parse float" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "pi: 3.14\n");
    try testing.expect(@abs(val.mapping.get("pi").?.float - 3.14) < 0.001);
}

test "parse float specials" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "a: .inf\nb: -.inf\nc: .nan\n");
    try testing.expect(std.math.isInf(val.mapping.get("a").?.float));
    const b = val.mapping.get("b").?.float;
    try testing.expect(std.math.isInf(b) and b < 0);
    try testing.expect(std.math.isNan(val.mapping.get("c").?.float));
}

test "parse nested mapping" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\outer:
        \\  inner: 42
        \\
    );
    const outer = val.mapping.get("outer").?;
    try testing.expectEqual(@as(i64, 42), outer.mapping.get("inner").?.integer);
}

test "parse nested mapping with quoted keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\outer:
        \\  "true": ON
        \\  'false': OFF
        \\
    );
    const outer = val.mapping.get("outer").?;
    try testing.expectEqualStrings("ON", outer.mapping.get("true").?.string);
    try testing.expectEqualStrings("OFF", outer.mapping.get("false").?.string);
}

test "parse block sequence" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\items:
        \\  - 1
        \\  - 2
        \\  - 3
        \\
    );
    const items = val.mapping.get("items").?.sequence;
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expectEqual(@as(i64, 1), items[0].integer);
    try testing.expectEqual(@as(i64, 3), items[2].integer);
}

test "parse flow mapping" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "{a: 1, b: 2}\n");
    try testing.expectEqual(@as(i64, 1), val.mapping.get("a").?.integer);
    try testing.expectEqual(@as(i64, 2), val.mapping.get("b").?.integer);
}

test "parse flow sequence" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "[1, 2, 3]\n");
    try testing.expectEqual(@as(usize, 3), val.sequence.len);
    try testing.expectEqual(@as(i64, 1), val.sequence[0].integer);
}

test "parse double quoted string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "msg: \"hello\\nworld\"\n");
    try testing.expectEqualStrings("hello\nworld", val.mapping.get("msg").?.string);
}

test "parse single quoted string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "msg: 'it''s'\n");
    try testing.expectEqualStrings("it's", val.mapping.get("msg").?.string);
}

test "parse comments ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\# top comment
        \\key: val # inline comment
        \\
    );
    try testing.expectEqualStrings("val", val.mapping.get("key").?.string);
}

test "parse literal block scalar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\msg: |
        \\  line1
        \\  line2
        \\
    );
    try testing.expectEqualStrings("line1\nline2\n", val.mapping.get("msg").?.string);
}

test "parse folded block scalar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\msg: >
        \\  line1
        \\  line2
        \\
    );
    try testing.expectEqualStrings("line1 line2\n", val.mapping.get("msg").?.string);
}

test "parse folded block scalar preserves blank lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\msg: >
        \\  line1
        \\
        \\  line2
        \\
    );
    try testing.expectEqualStrings("line1\nline2\n", val.mapping.get("msg").?.string);
}

test "parse folded block scalar preserves more-indented lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\msg: >
        \\  line1
        \\    indented
        \\  line3
        \\
    );
    try testing.expectEqualStrings("line1\n  indented\nline3\n", val.mapping.get("msg").?.string);
}

test "parse literal block scalar still preserves all newlines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\msg: |
        \\  line1
        \\  line2
        \\
    );
    try testing.expectEqualStrings("line1\nline2\n", val.mapping.get("msg").?.string);
}

test "explicit key with colon on next line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\? simple
        \\: value
        \\
    );
    try testing.expectEqualStrings("value", val.mapping.get("simple").?.string);
}

test "explicit key with same-line colon" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\? simple : value
        \\
    );
    try testing.expectEqualStrings("value", val.mapping.get("simple").?.string);
}

test "tag !!str forces string interpretation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\value: !!str true
        \\
    );
    try testing.expectEqualStrings("true", val.mapping.get("value").?.string);
}

test "tag !!int parses quoted integer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\count: !!int "42"
        \\
    );
    try testing.expectEqual(@as(i64, 42), val.mapping.get("count").?.integer);
}

test "tag !!bool rejects non-bool" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidYaml, parse(arena.allocator(),
        \\flag: !!bool maybe
        \\
    ));
}

test "tag !!float coerces integer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\v: !!float 7
        \\
    );
    try testing.expectEqual(@as(f64, 7.0), val.mapping.get("v").?.float);
}

test "tab in indent allowed by default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const yaml_input = "items:\n  - a\n  - b\n";
    const val = try parse(arena.allocator(), yaml_input);
    try testing.expectEqual(@as(usize, 2), val.mapping.get("items").?.sequence.len);
}

test "tab in indent rejected with strict_indent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const yaml_input = "items:\n\t- a\n";
    try testing.expectError(error.InvalidYaml, parseWith(arena.allocator(), yaml_input, .{ .strict_indent = true }));
}

test "yaml 1.1 booleans off by default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\enabled: yes
        \\country: NO
        \\
    );
    try testing.expectEqualStrings("yes", val.mapping.get("enabled").?.string);
    try testing.expectEqualStrings("NO", val.mapping.get("country").?.string);
}

test "yaml 1.1 booleans opt-in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parseWith(arena.allocator(),
        \\enabled: yes
        \\debug: off
        \\flag: On
        \\
    , .{ .yaml_11_booleans = true });
    try testing.expectEqual(true, val.mapping.get("enabled").?.boolean);
    try testing.expectEqual(false, val.mapping.get("debug").?.boolean);
    try testing.expectEqual(true, val.mapping.get("flag").?.boolean);
}

test "anchors are scoped per document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = parseAll(arena.allocator(),
        \\---
        \\base: &shared 1
        \\---
        \\copy: *shared
        \\
    );
    try testing.expectError(error.InvalidYaml, result);
}

test "anchors within a single document still resolve" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const docs = try parseAll(arena.allocator(),
        \\---
        \\base: &shared 1
        \\copy: *shared
        \\
    );
    try testing.expectEqual(@as(usize, 1), docs.len);
    try testing.expectEqual(@as(i64, 1), docs[0].mapping.get("base").?.integer);
    try testing.expectEqual(@as(i64, 1), docs[0].mapping.get("copy").?.integer);
}

test "parse empty document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "");
    try testing.expectEqual(Value.null_val, val);
}

test "parse sequence of mappings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\- name: a
        \\  val: 1
        \\- name: b
        \\  val: 2
        \\
    );
    try testing.expectEqual(@as(usize, 2), val.sequence.len);
    try testing.expectEqualStrings("a", val.sequence[0].mapping.get("name").?.string);
    try testing.expectEqual(@as(i64, 2), val.sequence[1].mapping.get("val").?.integer);
}

test "parse sequence of mappings with quoted keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(),
        \\- "name": a
        \\  'val': 1
        \\- "name": b
        \\  'val': 2
        \\
    );
    try testing.expectEqual(@as(usize, 2), val.sequence.len);
    try testing.expectEqualStrings("a", val.sequence[0].mapping.get("name").?.string);
    try testing.expectEqual(@as(i64, 2), val.sequence[1].mapping.get("val").?.integer);
}

test "parse unicode escape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "msg: \"\\u0041\"\n");
    try testing.expectEqualStrings("A", val.mapping.get("msg").?.string);
}

test "scalar type resolution" {
    try testing.expectEqual(Value.null_val, resolveScalarType("null", .plain));
    try testing.expectEqual(Value.null_val, resolveScalarType("~", .plain));
    try testing.expectEqual(Value.null_val, resolveScalarType("", .plain));
    try testing.expectEqual(true, resolveScalarType("true", .plain).boolean);
    try testing.expectEqual(false, resolveScalarType("false", .plain).boolean);
    try testing.expectEqual(@as(i64, 42), resolveScalarType("42", .plain).integer);
    try testing.expectEqual(@as(i64, -7), resolveScalarType("-7", .plain).integer);
    try testing.expect(@abs(resolveScalarType("3.14", .plain).float - 3.14) < 0.001);
    try testing.expectEqualStrings("hello", resolveScalarType("hello", .plain).string);
    // Quoted always string.
    try testing.expectEqualStrings("true", resolveScalarType("true", .single_quoted).string);
}

test "a flow sequence entry may be a single pair" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const val = try parse(arena.allocator(), "[a: 1, b, c: two]");
    try testing.expectEqual(@as(usize, 3), val.sequence.len);
    try testing.expectEqual(@as(i64, 1), val.sequence[0].mapping.get("a").?.integer);
    try testing.expectEqualStrings("b", val.sequence[1].string);
    try testing.expectEqualStrings("two", val.sequence[2].mapping.get("c").?.string);

    // A colon not followed by a space or a flow indicator stays in the scalar.
    const plain = try parse(arena.allocator(), "[a:1]");
    try testing.expectEqualStrings("a:1", plain.sequence[0].string);

    const empty = try parse(arena.allocator(), "[a: ]");
    try testing.expectEqual(Value.null_val, empty.sequence[0].mapping.get("a").?);
}

test "a flow sequence terminates on a key this Value cannot hold" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // These used to loop forever, allocating an entry per turn, because
    // parseFlowValue returned without consuming the colon.
    for ([_][]const u8{
        "[ [a]: 1 ]",
        "[ [[b,c]]: d ]",
        "---\n[\n  [ a, [ [[b,c]]: d, e]]: 23\n]\n",
    }) |input| {
        try testing.expectError(error.InvalidYaml, parse(arena.allocator(), input));
    }
}

test "flow collections clean up partial entries on allocation and syntax errors" {
    const Cases = struct {
        fn run(allocator: Allocator, input: []const u8, expected: ?ParseError) !void {
            const value = parse(allocator, input) catch |err| {
                if (err == error.OutOfMemory) return err;
                try testing.expectEqual(expected.?, err);
                return;
            };
            defer value.deinit(allocator);
            try testing.expect(expected == null);
        }
    };
    const inputs = .{
        .{ "[{key: 'first', key: 'last'}, {key: 'value'},]", null },
        .{ "[{key: 'first'}, {key: 'second'}", error.UnexpectedEof },
        .{ "{key: ['first', 'second'], ,}", error.InvalidYaml },
        .{ "{key: ['first', 'second']} trailing", error.InvalidYaml },
        .{ "{key: ['first', 'second']}\n---\nnext", error.InvalidYaml },
    };
    inline for (inputs) |item| {
        try testing.checkAllAllocationFailures(testing.allocator, Cases.run, .{ @as([]const u8, item[0]), @as(?ParseError, item[1]) });
    }
}

test "require a complete YAML document and a boundary between roots" {
    const invalid = [_][]const u8{
        "[1, 2] trailing", "{a: 1}\ntrailing",     "\"quoted\" extra",
        "a: 1\nstray",     "a: 1\n  b: 2",         "a: [1] b: 2",
        "- one\n  - two",  "- [1] - [2]",          "- name: a\n  stray",
        "[1]\n  ---\n[2]", "[1]\n...not-a-marker", "[1]\n... trailing",
    };
    for (invalid) |doc| {
        try testing.expectError(error.InvalidYaml, parse(testing.allocator, doc));
        try testing.expectError(error.InvalidYaml, parseAll(testing.allocator, doc));
    }
    try testing.expectError(error.InvalidYaml, parse(testing.allocator, "---\n[1]\n---\n[2]"));
}

test "markers delimit documents, not keys, indented data, or block scalar content" {
    const a = testing.allocator;
    const docs = try parseAll(
        a,
        "---\r\n---\r\n[1, # note\r\n 2]\r\n... # done\r\n" ++
            "---\n---word: 1\n...word: 2\n" ++
            "---\n  ---\n---\n|-\n  ...\n  ---\n...\n" ++
            "--- |\n\n--- >\n...\n--- [3]\n--- |+\n\n...\n",
    );
    defer {
        for (docs) |*d| d.deinit(a);
        a.free(docs);
    }
    try testing.expectEqual(@as(usize, 9), docs.len);
    try testing.expect(docs[0] == .null_val);
    try testing.expectEqual(@as(usize, 2), docs[1].sequence.len);
    try testing.expectEqual(@as(i64, 2), docs[1].sequence[1].integer);
    try testing.expectEqual(@as(i64, 1), docs[2].mapping.get("---word").?.integer);
    try testing.expectEqual(@as(i64, 2), docs[2].mapping.get("...word").?.integer);
    try testing.expectEqualStrings("---", docs[3].string);
    try testing.expectEqualStrings("...\n---", docs[4].string);
    try testing.expectEqualStrings("", docs[5].string);
    try testing.expectEqualStrings("", docs[6].string);
    try testing.expectEqual(@as(i64, 3), docs[7].sequence[0].integer);
    try testing.expectEqualStrings("\n", docs[8].string);
}

test "indentless sequence as mapping value still belongs to the document" {
    const doc = try parse(testing.allocator, "items:\n- a\n- b\ncount: 2\n");
    defer doc.deinit(testing.allocator);
    const items = doc.mapping.get("items").?.sequence;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("b", items[1].string);
    try testing.expectEqual(@as(i64, 2), doc.mapping.get("count").?.integer);
}

test "explicit suffix permits a bare next document and empty suffixes" {
    // YAML 1.2.2 §9.2: after an explicit suffix, the next document
    // need not carry a start marker. Additional suffixes are not documents.
    const a = testing.allocator;
    const docs = try parseAll(a, "a: 1\n... # eod\n...\n# next\nb: 2\n...\n...\n");
    defer {
        for (docs) |*d| d.deinit(a);
        a.free(docs);
    }
    try testing.expectEqual(@as(usize, 2), docs.len);
    try testing.expectEqual(@as(i64, 1), docs[0].mapping.get("a").?.integer);
    try testing.expectEqual(@as(i64, 2), docs[1].mapping.get("b").?.integer);
    try testing.expectError(error.InvalidYaml, parse(a, "a: 1\n...\nb: 2"));
    const only = try parse(a, "[1]\n...\n...\n");
    defer only.deinit(a);
    try testing.expectEqual(@as(i64, 1), only.sequence[0].integer);
}
