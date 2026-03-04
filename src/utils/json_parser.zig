const std = @import("std");

pub const StringMode = enum {
    slice_if_possible,
    copy,
};

pub const NumberMode = enum {
    auto,
    f64,
    i64,
    raw,
};

pub const DuplicateKeyPolicy = enum {
    @"error",
    first_wins,
    last_wins,
    allow,
};

pub const ParseOptions = struct {
    max_depth: u32 = 256,
    string_mode: StringMode = .slice_if_possible,
    number_mode: NumberMode = .auto,
    duplicate_keys: DuplicateKeyPolicy = .last_wins,
    object_index_min_members: usize = 8,
};

pub const Number = struct {
    i: ?i64,
    f: f64,
};

pub const Member = struct {
    key: []const u8,
    value: *Value,
};

pub const Object = struct {
    members: []const Member,
    // Open-addressed table of (member_index + 1). 0 means empty.
    slots: []const u32,
    mask: u32,

    pub fn get(self: *const Object, key: []const u8) ?*Value {
        if (self.slots.len > 0) {
            var idx: u32 = hashKey(key) & self.mask;
            var probes: usize = 0;
            while (probes < self.slots.len) : (probes += 1) {
                const slot = self.slots[idx];
                if (slot == 0) return null;
                const member = self.members[slot - 1];
                if (std.mem.eql(u8, member.key, key)) return member.value;
                idx = (idx + 1) & self.mask;
            }
            return null;
        }
        var i = self.members.len;
        while (i != 0) : (i -= 1) {
            const m = self.members[i - 1];
            if (std.mem.eql(u8, m.key, key)) return m.value;
        }
        return null;
    }
};

pub const Value = union(enum) {
    null_,
    boolean: bool,
    number: Number,
    number_raw: []const u8,
    string: []const u8,
    array: []const *Value,
    object: Object,

    pub fn asBool(self: *const Value) ?bool {
        return switch (self.*) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn asString(self: *const Value) ?[]const u8 {
        return switch (self.*) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asInt(self: *const Value) ?i64 {
        return switch (self.*) {
            .number => |n| n.i,
            .number_raw => |s| std.fmt.parseInt(i64, s, 10) catch null,
            else => null,
        };
    }

    pub fn asFloat(self: *const Value) ?f64 {
        return switch (self.*) {
            .number => |n| n.f,
            .number_raw => |s| std.fmt.parseFloat(f64, s) catch null,
            else => null,
        };
    }
};

pub const Document = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    root: *Value,
    source: Source,

    pub const Source = union(enum) {
        borrowed: []const u8,
        owned: []u8,
    };

    pub fn sourceInput(self: *const Document) []const u8 {
        return switch (self.source) {
            .borrowed => |s| s,
            .owned => |s| s,
        };
    }

    pub fn parse(allocator: std.mem.Allocator, src: []const u8, options: ParseOptions) !Document {
        return parseWithSource(allocator, .{ .borrowed = src }, options);
    }

    pub fn parseFromSlice(allocator: std.mem.Allocator, src: []const u8, options: ParseOptions) !Document {
        return parseWithSource(allocator, .{ .borrowed = src }, options);
    }

    pub fn parseFromReader(
        allocator: std.mem.Allocator,
        reader: anytype,
        max_bytes: usize,
        options: ParseOptions,
    ) !Document {
        const owned_buf = try reader.readAllAlloc(allocator, max_bytes);
        return parseWithSource(allocator, .{ .owned = owned_buf }, options);
    }

    fn parseWithSource(allocator: std.mem.Allocator, source: Source, options: ParseOptions) !Document {
        const in_bytes = switch (source) {
            .borrowed => |s| s,
            .owned => |s| s,
        };
        errdefer switch (source) {
            .borrowed => {},
            .owned => |buf| allocator.free(buf),
        };
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();

        var parser = Parser{
            .input = in_bytes,
            .pos = 0,
            .arena = arena.allocator(),
            .options = options,
            .depth = 0,
            .value_block = null,
        };

        const root = try parser.parseValue();
        parser.skipWhitespace();
        if (!parser.eof()) return error.TrailingCharacters;

        return .{
            .gpa = allocator,
            .arena = arena,
            .root = root,
            .source = source,
        };
    }

    pub fn deinit(self: *Document) void {
        const src = self.source;
        self.arena.deinit();
        switch (src) {
            .borrowed => {},
            .owned => |buf| self.gpa.free(buf),
        }
    }
};

const Parser = struct {
    input: []const u8,
    pos: usize,
    arena: std.mem.Allocator,
    options: ParseOptions,
    depth: u32,
    value_block: ?*ValueBlock,

    fn eof(self: *const Parser) bool {
        return self.pos >= self.input.len;
    }

    fn peek(self: *const Parser) u8 {
        return self.input[self.pos];
    }

    fn advance(self: *Parser) u8 {
        const c = self.input[self.pos];
        self.pos += 1;
        return c;
    }

    fn skipWhitespace(self: *Parser) void {
        var i = self.pos;
        while (i < self.input.len) {
            switch (self.input[i]) {
                ' ', '\n', '\r', '\t' => i += 1,
                else => break,
            }
        }
        self.pos = i;
    }

    fn parseValue(self: *Parser) anyerror!*Value {
        self.skipWhitespace();

        if (self.depth > self.options.max_depth) return error.MaxDepthExceeded;
        if (self.eof()) return error.UnexpectedEOF;

        self.depth += 1;
        defer self.depth -= 1;

        return switch (self.peek()) {
            'n' => self.parseNull(),
            't', 'f' => self.parseBool(),
            '"' => self.parseStringValue(),
            '[' => self.parseArray(),
            '{' => self.parseObject(),
            '-', '0'...'9' => self.parseNumber(),
            else => error.InvalidValue,
        };
    }

    fn parseNull(self: *Parser) anyerror!*Value {
        if (!self.consumeLiteral("null")) return error.InvalidLiteral;
        return self.allocValue(.{ .null_ = {} });
    }

    fn parseBool(self: *Parser) anyerror!*Value {
        if (self.consumeLiteral("true")) return self.allocValue(.{ .boolean = true });
        if (self.consumeLiteral("false")) return self.allocValue(.{ .boolean = false });
        return error.InvalidLiteral;
    }

    fn parseNumber(self: *Parser) anyerror!*Value {
        const start = self.pos;
        var is_float = false;

        if (self.peek() == '-') {
            _ = self.advance();
            if (self.eof()) return error.ExpectedDigit;
        }

        if (self.peek() == '0') {
            _ = self.advance();
        } else {
            try self.consumeDigits();
        }

        if (!self.eof() and self.peek() == '.') {
            is_float = true;
            _ = self.advance();
            try self.consumeDigits();
        }

        if (!self.eof() and (self.peek() == 'e' or self.peek() == 'E')) {
            is_float = true;
            _ = self.advance();
            if (!self.eof() and (self.peek() == '+' or self.peek() == '-')) _ = self.advance();
            try self.consumeDigits();
        }

        const slice = self.input[start..self.pos];
        switch (self.options.number_mode) {
            .raw => return self.allocValue(.{ .number_raw = slice }),
            .i64 => {
                if (is_float) return error.InvalidNumber;
                const iv = try parseI64Strict(slice);
                return self.allocValue(.{ .number = .{ .i = iv, .f = @floatFromInt(iv) } });
            },
            .f64 => {
                const fv = try std.fmt.parseFloat(f64, slice);
                return self.allocValue(.{ .number = .{ .i = null, .f = fv } });
            },
            .auto => {
                if (!is_float) {
                    if (parseI64Strict(slice)) |iv| {
                        return self.allocValue(.{ .number = .{ .i = iv, .f = @floatFromInt(iv) } });
                    } else |_| {
                        const fv = try std.fmt.parseFloat(f64, slice);
                        return self.allocValue(.{ .number = .{ .i = null, .f = fv } });
                    }
                }
                const fv = try std.fmt.parseFloat(f64, slice);
                return self.allocValue(.{ .number = .{ .i = null, .f = fv } });
            },
        }
    }

    fn consumeDigits(self: *Parser) !void {
        if (self.eof() or !std.ascii.isDigit(self.peek())) return error.ExpectedDigit;
        _ = self.advance(); // consumed at least one digit
        const remaining = self.input.len - self.pos;
        if (remaining < 32) {
            while (!self.eof() and std.ascii.isDigit(self.peek())) {
                _ = self.advance();
            }
            return;
        }
        while (!self.eof() and std.ascii.isDigit(self.peek())) {
            self.consumeDigitsSimd();
            if (!self.eof() and std.ascii.isDigit(self.peek())) _ = self.advance();
        }
    }

    // SIMD-accelerated digit scanner for long numeric runs.
    fn consumeDigitsSimd(self: *Parser) void {
        const lanes = 16;
        const Vec = @Vector(lanes, u8);
        while (self.pos + lanes <= self.input.len) {
            var chunk: [lanes]u8 = undefined;
            @memcpy(chunk[0..], self.input[self.pos .. self.pos + lanes]);
            const v: Vec = chunk;
            const ge0: @Vector(lanes, bool) = v >= @as(Vec, @splat('0'));
            const le9: @Vector(lanes, bool) = v <= @as(Vec, @splat('9'));
            const is_digit: @Vector(lanes, bool) = ge0 & le9;
            if (@reduce(.And, is_digit)) {
                self.pos += lanes;
                continue;
            }
            for (chunk, 0..) |c, i| {
                if (c < '0' or c > '9') {
                    self.pos += i;
                    return;
                }
            }
            self.pos += lanes;
        }
    }

    fn parseStringValue(self: *Parser) anyerror!*Value {
        const s = try self.parseString();
        return self.allocValue(.{ .string = s });
    }

    fn parseString(self: *Parser) ![]const u8 {
        if (self.eof() or self.advance() != '"') return error.ExpectedString;

        const start = self.pos;
        var has_escape = false;
        var i = self.pos;
        while (i < self.input.len) {
            const c = self.input[i];
            i += 1;
            if (c == '"') {
                self.pos = i;
                const raw = self.input[start .. self.pos - 1];
                if (!has_escape and self.options.string_mode == .slice_if_possible) return raw;
                return self.unescapeString(raw);
            }
            if (c == '\\') has_escape = true;
            if (c < 0x20) return error.InvalidString;
        }
        return error.UnexpectedEOF;
    }

    fn unescapeString(self: *Parser, raw: []const u8) ![]const u8 {
        // Unescaped output cannot exceed raw.len bytes.
        var out = try self.arena.alloc(u8, raw.len);
        var out_i: usize = 0;

        var i: usize = 0;
        while (i < raw.len) {
            const c = raw[i];
            if (c != '\\') {
                out[out_i] = c;
                out_i += 1;
                i += 1;
                continue;
            }

            i += 1;
            if (i >= raw.len) return error.InvalidEscape;
            const esc = raw[i];
            i += 1;

            switch (esc) {
                '"' => {
                    out[out_i] = '"';
                    out_i += 1;
                },
                '\\' => {
                    out[out_i] = '\\';
                    out_i += 1;
                },
                '/' => {
                    out[out_i] = '/';
                    out_i += 1;
                },
                'b' => {
                    out[out_i] = 0x08;
                    out_i += 1;
                },
                'f' => {
                    out[out_i] = 0x0c;
                    out_i += 1;
                },
                'n' => {
                    out[out_i] = '\n';
                    out_i += 1;
                },
                'r' => {
                    out[out_i] = '\r';
                    out_i += 1;
                },
                't' => {
                    out[out_i] = '\t';
                    out_i += 1;
                },
                'u' => {
                    if (i + 4 > raw.len) return error.InvalidUnicodeEscape;
                    const cp = try parseHex4(raw[i .. i + 4]);
                    i += 4;
                    out_i += try appendUtf8Slice(out[out_i..], cp);
                },
                else => return error.InvalidEscape,
            }
        }

        return out[0..out_i];
    }

    fn parseArray(self: *Parser) anyerror!*Value {
        _ = self.advance(); // '['

        var list = std.ArrayListUnmanaged(*Value){};
        self.skipWhitespace();

        if (!self.eof() and self.peek() == ']') {
            _ = self.advance();
            return self.allocValue(.{ .array = &[_]*Value{} });
        }

        while (true) {
            const v = try self.parseValue();
            try list.append(self.arena, v);

            self.skipWhitespace();
            if (self.eof()) return error.UnexpectedEOF;

            if (self.peek() == ']') {
                _ = self.advance();
                break;
            }
            if (self.peek() != ',') return error.ExpectedComma;
            _ = self.advance();
        }

        const slice = try list.toOwnedSlice(self.arena);
        return self.allocValue(.{ .array = slice });
    }

    fn parseObject(self: *Parser) anyerror!*Value {
        _ = self.advance(); // '{'

        var list = std.ArrayListUnmanaged(Member){};
        self.skipWhitespace();

        var key_index: std.StringHashMapUnmanaged(usize) = .empty;
        var key_index_enabled = false;
        defer key_index.deinit(self.arena);

        if (!self.eof() and self.peek() == '}') {
            _ = self.advance();
            return self.allocValue(.{ .object = .{
                .members = &[_]Member{},
                .slots = &[_]u32{},
                .mask = 0,
            } });
        }

        while (true) {
            self.skipWhitespace();
            if (self.eof() or self.peek() != '"') return error.ExpectedString;
            const key = try self.parseString();

            self.skipWhitespace();
            if (self.eof() or self.advance() != ':') return error.ExpectedColon;

            const value = try self.parseValue();
            switch (self.options.duplicate_keys) {
                .allow, .last_wins => try list.append(self.arena, .{ .key = key, .value = value }),
                .@"error", .first_wins => {
                    // For small objects linear scan is cheaper than hash map setup.
                    if (!key_index_enabled and list.items.len >= 8) {
                        key_index_enabled = true;
                        for (list.items, 0..) |m, idx| {
                            key_index.put(self.arena, m.key, idx) catch {};
                        }
                    }

                    const found_index = if (key_index_enabled)
                        key_index.get(key)
                    else blk: {
                        var idx_found: ?usize = null;
                        for (list.items, 0..) |m, idx| {
                            if (std.mem.eql(u8, m.key, key)) {
                                idx_found = idx;
                                break;
                            }
                        }
                        break :blk idx_found;
                    };
                    if (found_index) |_| {
                        switch (self.options.duplicate_keys) {
                            .@"error" => return error.DuplicateKey,
                            .first_wins => {},
                            .last_wins, .allow => unreachable,
                        }
                    } else {
                        const new_idx = list.items.len;
                        try list.append(self.arena, .{ .key = key, .value = value });
                        if (key_index_enabled) {
                            try key_index.put(self.arena, key, new_idx);
                        }
                    }
                },
            }

            self.skipWhitespace();
            if (self.eof()) return error.UnexpectedEOF;

            if (self.peek() == '}') {
                _ = self.advance();
                break;
            }
            if (self.peek() != ',') return error.ExpectedComma;
            _ = self.advance();
        }

        const slice = try list.toOwnedSlice(self.arena);
        const index = if (slice.len >= self.options.object_index_min_members)
            try buildObjectIndex(self.arena, slice)
        else
            ObjectIndex{ .slots = &[_]u32{}, .mask = 0 };
        return self.allocValue(.{ .object = .{
            .members = slice,
            .slots = index.slots,
            .mask = index.mask,
        } });
    }

    fn consumeLiteral(self: *Parser, lit: []const u8) bool {
        if (self.input.len - self.pos < lit.len) return false;
        if (!std.mem.eql(u8, self.input[self.pos..][0..lit.len], lit)) return false;
        self.pos += lit.len;
        return true;
    }

    fn allocValue(self: *Parser, v: Value) !*Value {
        if (self.value_block == null or self.value_block.?.used >= ValueBlock.capacity) {
            const b = try self.arena.create(ValueBlock);
            b.* = .{
                .next = self.value_block,
                .used = 0,
                .items = undefined,
            };
            self.value_block = b;
        }
        const blk = self.value_block.?;
        const ptr = &blk.items[blk.used];
        blk.used += 1;
        ptr.* = v;
        return ptr;
    }
};

const ValueBlock = struct {
    next: ?*ValueBlock,
    used: u16,
    items: [capacity]Value,

    const capacity: u16 = 512;
};

fn parseHex4(bytes: []const u8) !u21 {
    var cp: u21 = 0;
    for (bytes) |b| {
        cp <<= 4;
        cp |= switch (b) {
            '0'...'9' => b - '0',
            'a'...'f' => b - 'a' + 10,
            'A'...'F' => b - 'A' + 10,
            else => return error.InvalidUnicodeEscape,
        };
    }
    return cp;
}

fn appendUtf8(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, cp: u21) !void {
    if (cp <= 0x7F) {
        try list.append(allocator, @as(u8, @intCast(cp)));
    } else if (cp <= 0x7FF) {
        try list.append(allocator, 0xC0 | @as(u8, @intCast(cp >> 6)));
        try list.append(allocator, 0x80 | @as(u8, @intCast(cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        try list.append(allocator, 0xE0 | @as(u8, @intCast(cp >> 12)));
        try list.append(allocator, 0x80 | @as(u8, @intCast((cp >> 6) & 0x3F)));
        try list.append(allocator, 0x80 | @as(u8, @intCast(cp & 0x3F)));
    } else {
        try list.append(allocator, 0xF0 | @as(u8, @intCast(cp >> 18)));
        try list.append(allocator, 0x80 | @as(u8, @intCast((cp >> 12) & 0x3F)));
        try list.append(allocator, 0x80 | @as(u8, @intCast((cp >> 6) & 0x3F)));
        try list.append(allocator, 0x80 | @as(u8, @intCast(cp & 0x3F)));
    }
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn parseI64Strict(lex: []const u8) !i64 {
    if (lex.len == 0) return error.InvalidNumber;

    var negative = false;
    var i: usize = 0;
    if (lex[0] == '-') {
        negative = true;
        i = 1;
        if (i >= lex.len) return error.InvalidNumber;
    }

    const limit: u64 = if (negative) 9223372036854775808 else 9223372036854775807;
    var acc: u64 = 0;
    while (i < lex.len) : (i += 1) {
        const c = lex[i];
        if (!isDigit(c)) return error.InvalidNumber;
        const d: u64 = @as(u64, c - '0');
        if (acc > (limit - d) / 10) return error.NumberOutOfRange;
        acc = (acc * 10) + d;
    }

    if (!negative) return @as(i64, @intCast(acc));
    if (acc == 9223372036854775808) return std.math.minInt(i64);
    return -@as(i64, @intCast(acc));
}

fn appendUtf8Slice(out: []u8, cp: u21) !usize {
    if (cp <= 0x7F) {
        out[0] = @as(u8, @intCast(cp));
        return 1;
    } else if (cp <= 0x7FF) {
        out[0] = 0xC0 | @as(u8, @intCast(cp >> 6));
        out[1] = 0x80 | @as(u8, @intCast(cp & 0x3F));
        return 2;
    } else if (cp <= 0xFFFF) {
        out[0] = 0xE0 | @as(u8, @intCast(cp >> 12));
        out[1] = 0x80 | @as(u8, @intCast((cp >> 6) & 0x3F));
        out[2] = 0x80 | @as(u8, @intCast(cp & 0x3F));
        return 3;
    } else {
        out[0] = 0xF0 | @as(u8, @intCast(cp >> 18));
        out[1] = 0x80 | @as(u8, @intCast((cp >> 12) & 0x3F));
        out[2] = 0x80 | @as(u8, @intCast((cp >> 6) & 0x3F));
        out[3] = 0x80 | @as(u8, @intCast(cp & 0x3F));
        return 4;
    }
}

const ObjectIndex = struct {
    slots: []const u32,
    mask: u32,
};

fn hashKey(key: []const u8) u32 {
    return @as(u32, @truncate(std.hash.Wyhash.hash(0, key)));
}

fn buildObjectIndex(allocator: std.mem.Allocator, members: []const Member) !ObjectIndex {
    if (members.len == 0) {
        return .{ .slots = &[_]u32{}, .mask = 0 };
    }

    var cap: usize = 1;
    while (cap < members.len * 2) cap <<= 1;

    const slots = try allocator.alloc(u32, cap);
    @memset(slots, 0);
    const mask: u32 = @intCast(cap - 1);

    for (members, 0..) |m, i| {
        var idx: u32 = hashKey(m.key) & mask;
        while (true) {
            const slot = slots[idx];
            if (slot == 0) {
                slots[idx] = @as(u32, @intCast(i + 1));
                break;
            }
            const existing = members[slot - 1];
            if (std.mem.eql(u8, existing.key, m.key)) {
                // Keep latest for deterministic last-wins get().
                slots[idx] = @as(u32, @intCast(i + 1));
                break;
            }
            idx = (idx + 1) & mask;
        }
    }

    return .{
        .slots = slots,
        .mask = mask,
    };
}

test "json_parser_basic" {
    var doc = try Document.parse(std.testing.allocator, "{\"ok\":true,\"n\":42,\"s\":\"hi\"}", .{});
    defer doc.deinit();
    try std.testing.expect(doc.root.* == .object);
    const obj = doc.root.object;
    try std.testing.expect(obj.get("ok").?.asBool().?);
    try std.testing.expectEqual(@as(i64, 42), obj.get("n").?.asInt().?);
    try std.testing.expectEqualStrings("hi", obj.get("s").?.asString().?);
    try std.testing.expect(obj.slots.len == 0);
}

test "json_parser_escape" {
    var doc = try Document.parse(std.testing.allocator, "{\"s\":\"a\\n\\u0041\"}", .{});
    defer doc.deinit();
    const s = doc.root.object.get("s").?.asString().?;
    try std.testing.expectEqualStrings("a\nA", s);
}

test "json_parser_duplicate_policy" {
    // default last_wins
    var doc1 = try Document.parse(std.testing.allocator, "{\"k\":1,\"k\":2}", .{});
    defer doc1.deinit();
    try std.testing.expectEqual(@as(i64, 2), doc1.root.object.get("k").?.asInt().?);

    // first_wins
    var doc2 = try Document.parse(std.testing.allocator, "{\"k\":1,\"k\":2}", .{ .duplicate_keys = .first_wins });
    defer doc2.deinit();
    try std.testing.expectEqual(@as(i64, 1), doc2.root.object.get("k").?.asInt().?);

    // error
    try std.testing.expectError(error.DuplicateKey, Document.parse(std.testing.allocator, "{\"k\":1,\"k\":2}", .{ .duplicate_keys = .@"error" }));
}

test "json_parser_number_mode_raw" {
    var doc = try Document.parse(std.testing.allocator, "{\"n\":123}", .{ .number_mode = .raw });
    defer doc.deinit();
    const n = doc.root.object.get("n").?;
    try std.testing.expect(n.* == .number_raw);
    try std.testing.expectEqualStrings("123", n.number_raw);
}
