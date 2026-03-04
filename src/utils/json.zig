const std = @import("std");

// ============================================================================
// Section 1: Tokenizer (private)
// ============================================================================

const TokenKind = enum {
    l_brace,
    r_brace,
    l_bracket,
    r_bracket,
    comma,
    colon,
    string,
    number,
    true_,
    false_,
    null_,
    eof,
};

const Token = struct {
    kind: TokenKind,
    start: usize,
    end: usize,
    lexeme: []const u8,
};

const ScanMode = enum {
    strict,
    fast_trusted,
};

const Scanner = struct {
    input: []const u8,
    pos: usize,
    mode: ScanMode,

    fn init(input: []const u8) Scanner {
        return .{ .input = input, .pos = 0, .mode = .strict };
    }

    fn initFast(input: []const u8) Scanner {
        return .{ .input = input, .pos = 0, .mode = .fast_trusted };
    }

    fn next(self: *Scanner) !Token {
        self.skipWhitespace();
        if (self.pos >= self.input.len) {
            return .{ .kind = .eof, .start = self.pos, .end = self.pos, .lexeme = "" };
        }

        const start = self.pos;
        const c = self.advance();
        switch (c) {
            '{' => return self.simple(.l_brace, start),
            '}' => return self.simple(.r_brace, start),
            '[' => return self.simple(.l_bracket, start),
            ']' => return self.simple(.r_bracket, start),
            ',' => return self.simple(.comma, start),
            ':' => return self.simple(.colon, start),
            '"' => {
                if (self.mode == .strict) return try self.scanStringStrict(start);
                return try self.scanStringFast(start);
            },
            't' => return self.scanKeyword(start, "rue", .true_),
            'f' => return self.scanKeyword(start, "alse", .false_),
            'n' => return self.scanKeyword(start, "ull", .null_),
            '-', '0'...'9' => {
                self.scanNumber();
                return .{ .kind = .number, .start = start, .end = self.pos, .lexeme = self.input[start..self.pos] };
            },
            else => return error.InvalidToken,
        }
    }

    fn simple(self: *Scanner, kind: TokenKind, start: usize) Token {
        return .{ .kind = kind, .start = start, .end = self.pos, .lexeme = self.input[start..self.pos] };
    }

    fn scanKeyword(self: *Scanner, start: usize, suffix: []const u8, kind: TokenKind) !Token {
        if (self.pos + suffix.len > self.input.len) return error.UnexpectedEOF;
        if (!std.mem.eql(u8, self.input[self.pos .. self.pos + suffix.len], suffix)) return error.InvalidToken;
        self.pos += suffix.len;
        return .{ .kind = kind, .start = start, .end = self.pos, .lexeme = self.input[start..self.pos] };
    }

    fn scanStringStrict(self: *Scanner, start: usize) !Token {
        var i = self.pos;
        while (i < self.input.len) {
            const c = self.input[i];
            i += 1;
            if (c == '"') {
                self.pos = i;
                return .{ .kind = .string, .start = start, .end = self.pos, .lexeme = self.input[start..self.pos] };
            }
            if (c == '\\') {
                if (i >= self.input.len) return error.UnexpectedEOF;
                i += 1;
                continue;
            }
            if (c < 0x20) return error.InvalidString;
        }
        return error.UnexpectedEOF;
    }

    fn scanStringFast(self: *Scanner, start: usize) !Token {
        var i = self.pos;
        while (i < self.input.len) {
            const c = self.input[i];
            i += 1;
            if (c == '"') {
                self.pos = i;
                return .{ .kind = .string, .start = start, .end = self.pos, .lexeme = self.input[start..self.pos] };
            }
            if (c == '\\') {
                if (i >= self.input.len) return error.UnexpectedEOF;
                i += 1;
            }
        }
        return error.UnexpectedEOF;
    }

    fn scanNumber(self: *Scanner) void {
        var i = self.pos;
        if (i < self.input.len and self.input[i] == '-') i += 1;
        if (i >= self.input.len) {
            self.pos = i;
            return;
        }

        if (self.input[i] == '0') {
            i += 1;
        } else {
            while (i < self.input.len) {
                const c = self.input[i];
                if (c < '0' or c > '9') break;
                i += 1;
            }
        }

        if (i < self.input.len and self.input[i] == '.') {
            i += 1;
            while (i < self.input.len) {
                const c = self.input[i];
                if (c < '0' or c > '9') break;
                i += 1;
            }
        }

        if (i < self.input.len and (self.input[i] == 'e' or self.input[i] == 'E')) {
            i += 1;
            if (i < self.input.len and (self.input[i] == '+' or self.input[i] == '-')) i += 1;
            while (i < self.input.len) {
                const c = self.input[i];
                if (c < '0' or c > '9') break;
                i += 1;
            }
        }
        self.pos = i;
    }

    fn skipWhitespace(self: *Scanner) void {
        var i = self.pos;
        while (i < self.input.len) {
            switch (self.input[i]) {
                ' ', '\n', '\r', '\t' => i += 1,
                else => break,
            }
        }
        self.pos = i;
    }

    fn advance(self: *Scanner) u8 {
        const c = self.input[self.pos];
        self.pos += 1;
        return c;
    }
};

// ============================================================================
// Section 2: DOM Parser types (public)
// ============================================================================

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

// ============================================================================
// Section 3: DOM Parser internals (private)
// ============================================================================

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
            const is_digit_vec: @Vector(lanes, bool) = ge0 & le9;
            if (@reduce(.And, is_digit_vec)) {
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
        const out = try self.arena.alloc(u8, raw.len);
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
        if (!std.ascii.isDigit(c)) return error.InvalidNumber;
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

// ============================================================================
// Section 4: Top-level parse() convenience function (public)
// ============================================================================

pub fn parse(allocator: std.mem.Allocator, input: []const u8, options: ParseOptions) !Document {
    return Document.parse(allocator, input, options);
}

// ============================================================================
// Section 5: Body wrapper (public)
// ============================================================================

pub const Body = struct {
    doc: Document,
    obj: *const Object,

    pub fn parse(allocator: std.mem.Allocator, input: []const u8) !Body {
        var doc = try Document.parse(allocator, input, .{});
        errdefer doc.deinit();
        if (doc.root.* != .object) return error.ExpectedJsonObject;
        return .{
            .doc = doc,
            .obj = &doc.root.object,
        };
    }

    pub fn deinit(self: *Body) void {
        self.doc.deinit();
    }

    pub fn getString(self: *const Body, key: []const u8) ?[]const u8 {
        const v = self.obj.get(key) orelse return null;
        return v.asString();
    }

    pub fn getNumberU32(self: *const Body, key: []const u8) ?u32 {
        const v = self.obj.get(key) orelse return null;
        if (v.asInt()) |i| {
            if (i < 0) return null;
            return @as(u32, @intCast(i));
        }
        if (v.asFloat()) |f| {
            if (f < 0) return null;
            const truncated = @floor(f);
            if (truncated != f) return null;
            if (truncated > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return null;
            return @as(u32, @intFromFloat(truncated));
        }
        if (v.asString()) |s| {
            return std.fmt.parseInt(u32, s, 10) catch null;
        }
        return null;
    }

    pub fn getBool(self: *const Body, key: []const u8) ?bool {
        const v = self.obj.get(key) orelse return null;
        return v.asBool();
    }
};

// ============================================================================
// Section 6: Fast-path error type and helpers (public error type, private helpers)
// ============================================================================

pub const FastParseError = error{
    InvalidJson,
    ExpectedObject,
    ExpectedKey,
    ExpectedColon,
    ExpectedCommaOrEnd,
    UnexpectedEof,
    FastPathUnsupported,
    InvalidFieldType,
    InvalidNumber,
    NumberOutOfRange,
};

fn parseStringTokenFast(tok: Token) FastParseError![]const u8 {
    if (tok.lexeme.len < 2) return error.InvalidJson;
    if (tok.lexeme[0] != '"' or tok.lexeme[tok.lexeme.len - 1] != '"') return error.InvalidJson;
    const inner = tok.lexeme[1 .. tok.lexeme.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') != null) return error.FastPathUnsupported;
    return inner;
}

fn parseU32Token(lex: []const u8) FastParseError!u32 {
    if (lex.len == 0) return error.InvalidNumber;
    if (lex[0] == '-') return error.InvalidNumber;
    var acc: u64 = 0;
    for (lex) |c| {
        if (c < '0' or c > '9') return error.InvalidNumber;
        const d: u64 = @as(u64, c - '0');
        if (acc > (@as(u64, std.math.maxInt(u32)) - d) / 10) return error.NumberOutOfRange;
        acc = (acc * 10) + d;
    }
    return @as(u32, @intCast(acc));
}

fn parseBoolToken(tok: Token) FastParseError!bool {
    return switch (tok.kind) {
        .true_ => true,
        .false_ => false,
        else => error.InvalidFieldType,
    };
}

fn skipNestedValue(scanner: *Scanner, first: Token) FastParseError!void {
    switch (first.kind) {
        .l_brace, .l_bracket => {},
        else => return,
    }

    var depth: usize = 1;
    while (depth > 0) {
        const t = scanner.next() catch return error.InvalidJson;
        switch (t.kind) {
            .l_brace, .l_bracket => depth += 1,
            .r_brace, .r_bracket => depth -= 1,
            .eof => return error.UnexpectedEof,
            else => {},
        }
    }
}

// ============================================================================
// Section 7: snakeToCamelQuoted comptime helper (private)
// ============================================================================

fn snakeToCamelQuoted(comptime name: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "\"";
        var capitalize_next = false;
        for (name) |c| {
            if (c == '_') {
                capitalize_next = true;
            } else if (capitalize_next) {
                out = out ++ &[_]u8{std.ascii.toUpper(c)};
                capitalize_next = false;
            } else {
                out = out ++ &[_]u8{c};
            }
        }
        return out ++ "\"";
    }
}

// ============================================================================
// Section 8: Generic parseFast(T) (public)
// ============================================================================

/// Zero-allocation fast-path parser for flat JSON objects into a comptime-known struct.
/// All struct fields must be optional with default null. Supported inner types: `[]const u8`, `u32`, `bool`.
pub fn parseFast(comptime T: type, input: []const u8) FastParseError!T {
    var out: T = .{};
    var scanner = Scanner.init(input);
    const first = scanner.next() catch return error.InvalidJson;
    if (first.kind != .l_brace) return error.ExpectedObject;
    var tok = scanner.next() catch return error.InvalidJson;
    if (tok.kind == .r_brace) return out;

    while (true) {
        if (tok.kind != .string) return error.ExpectedKey;
        if (std.mem.indexOfScalar(u8, tok.lexeme, '\\') != null) return error.FastPathUnsupported;
        const key_lex = tok.lexeme;
        tok = scanner.next() catch return error.InvalidJson;
        if (tok.kind != .colon) return error.ExpectedColon;
        const val_tok = scanner.next() catch return error.InvalidJson;

        inline for (@typeInfo(T).@"struct".fields) |field| {
            const json_key = comptime snakeToCamelQuoted(field.name);
            if (std.mem.eql(u8, key_lex, json_key)) {
                const Inner = @typeInfo(field.type).optional.child;
                switch (@typeInfo(Inner)) {
                    .pointer => {
                        if (val_tok.kind != .string) return error.InvalidFieldType;
                        @field(out, field.name) = try parseStringTokenFast(val_tok);
                    },
                    .int => {
                        if (val_tok.kind != .number) return error.InvalidFieldType;
                        @field(out, field.name) = try parseU32Token(val_tok.lexeme);
                    },
                    .bool => {
                        @field(out, field.name) = try parseBoolToken(val_tok);
                    },
                    else => @compileError("parseFast: unsupported field type " ++ @typeName(Inner)),
                }
            }
        }

        switch (val_tok.kind) {
            .l_brace, .l_bracket => try skipNestedValue(&scanner, val_tok),
            else => {},
        }

        tok = scanner.next() catch return error.InvalidJson;
        switch (tok.kind) {
            .comma => tok = scanner.next() catch return error.InvalidJson,
            .r_brace => break,
            else => return error.ExpectedCommaOrEnd,
        }
    }
    return out;
}

// ============================================================================
// Section 9: Field-based parsing internals for decode (private)
// ============================================================================

const FieldType = enum {
    string,
    u32,
    boolean,
};

const Field = struct {
    key: []const u8,
    typ: FieldType,
    found: bool = false,
    string_value: ?[]const u8 = null,
    u32_value: ?u32 = null,
    bool_value: ?bool = null,
};

fn parseFields(input: []const u8, fields: []Field) FastParseError!void {
    var visitor = ParseFieldsVisitor{ .fields = fields };
    try iterateTopLevelFields(input, &visitor);
}

fn iterateTopLevelFields(input: []const u8, visitor: anytype) FastParseError!void {
    var scanner = Scanner.init(input);
    const first = scanner.next() catch return error.InvalidJson;
    if (first.kind != .l_brace) return error.ExpectedObject;

    var tok = scanner.next() catch return error.InvalidJson;
    if (tok.kind == .r_brace) return;

    while (true) {
        if (tok.kind != .string) return error.ExpectedKey;
        const key = try parseStringTokenFast(tok);

        tok = scanner.next() catch return error.InvalidJson;
        if (tok.kind != .colon) return error.ExpectedColon;

        const value_tok = scanner.next() catch return error.InvalidJson;
        try visitor.onField(key, value_tok);
        switch (value_tok.kind) {
            .l_brace, .l_bracket => try skipNestedValue(&scanner, value_tok),
            else => {},
        }

        tok = scanner.next() catch return error.InvalidJson;
        switch (tok.kind) {
            .comma => tok = scanner.next() catch return error.InvalidJson,
            .r_brace => break,
            else => return error.ExpectedCommaOrEnd,
        }
    }
}

const ParseFieldsVisitor = struct {
    fields: []Field,
    fn onField(self: *@This(), key: []const u8, tok: Token) FastParseError!void {
        if (findField(self.fields, key)) |f| {
            try assignField(f, tok);
        }
    }
};

fn findField(fields: []Field, key: []const u8) ?*Field {
    for (fields) |*f| {
        if (std.mem.eql(u8, f.key, key)) return f;
    }
    return null;
}

fn assignField(field: *Field, tok: Token) FastParseError!void {
    switch (field.typ) {
        .string => {
            if (tok.kind != .string) return error.InvalidFieldType;
            field.string_value = try parseStringTokenFast(tok);
            field.found = true;
        },
        .u32 => {
            if (tok.kind != .number) return error.InvalidFieldType;
            field.u32_value = try parseU32Token(tok.lexeme);
            field.found = true;
        },
        .boolean => {
            switch (tok.kind) {
                .true_ => field.bool_value = true,
                .false_ => field.bool_value = false,
                else => return error.InvalidFieldType,
            }
            field.found = true;
        },
    }
}

// ============================================================================
// Section 10: StreamingWriter (public)
// ============================================================================

pub fn StreamingWriter(comptime WriterType: type) type {
    return struct {
        inner: WriterType,
        depth: usize,
        needs_comma: [64]bool,

        const Self = @This();
        const Error = WriterType.Error;

        pub fn init(writer: WriterType) Self {
            return .{
                .inner = writer,
                .depth = 0,
                .needs_comma = [_]bool{false} ** 64,
            };
        }

        fn writeCommaIfNeeded(self: *Self) Error!void {
            if (self.depth > 0 and self.needs_comma[self.depth]) {
                try self.inner.writeByte(',');
            }
            if (self.depth > 0) {
                self.needs_comma[self.depth] = true;
            }
        }

        pub fn beginObject(self: *Self) !void {
            try self.writeCommaIfNeeded();
            try self.inner.writeByte('{');
            self.depth += 1;
            if (self.depth >= self.needs_comma.len) {
                self.depth -= 1;
                return error.MaxDepthExceeded;
            }
            self.needs_comma[self.depth] = false;
        }

        pub fn endObject(self: *Self) Error!void {
            self.depth -= 1;
            try self.inner.writeByte('}');
        }

        pub fn beginArray(self: *Self) !void {
            try self.writeCommaIfNeeded();
            try self.inner.writeByte('[');
            self.depth += 1;
            if (self.depth >= self.needs_comma.len) {
                self.depth -= 1;
                return error.MaxDepthExceeded;
            }
            self.needs_comma[self.depth] = false;
        }

        pub fn endArray(self: *Self) Error!void {
            self.depth -= 1;
            try self.inner.writeByte(']');
        }

        /// Write a key-value pair inside an object.
        pub fn field(self: *Self, key: []const u8, value: anytype) !void {
            try self.writeCommaIfNeeded();
            try writeStringEscaped(self.inner, key);
            try self.inner.writeByte(':');
            try writeAnyValue(self.inner, value);
        }

        /// Write just a key (for complex values - follow with beginObject/beginArray).
        /// The next call (beginObject/beginArray) should not emit a comma since
        /// it is the value part of this key-value pair.
        pub fn fieldKey(self: *Self, key: []const u8) Error!void {
            try self.writeCommaIfNeeded();
            try writeStringEscaped(self.inner, key);
            try self.inner.writeByte(':');
            // Suppress the comma for the immediately following value
            // (beginObject/beginArray/element) at this depth level.
            if (self.depth > 0) {
                self.needs_comma[self.depth] = false;
            }
        }

        /// Write a value as an array element.
        pub fn element(self: *Self, value: anytype) !void {
            try self.writeCommaIfNeeded();
            try writeAnyValue(self.inner, value);
        }

        /// Write raw pre-formatted JSON bytes.
        pub fn raw(self: *Self, bytes: []const u8) Error!void {
            try self.writeCommaIfNeeded();
            try self.inner.writeAll(bytes);
        }
    };
}

/// Convenience constructor for StreamingWriter — avoids spelling out the writer type.
pub fn streamingWriter(writer: anytype) StreamingWriter(@TypeOf(writer)) {
    return StreamingWriter(@TypeOf(writer)).init(writer);
}

// ============================================================================
// Section 11: writeAnyValue + writeStringEscaped helpers (private)
// ============================================================================

fn writeStringEscaped(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    // Short strings are faster with a simple byte loop.
    if (s.len <= 24) {
        for (s) |c| switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{@as(u16, c)});
                } else {
                    try writer.writeByte(c);
                }
            },
        };
        try writer.writeByte('"');
        return;
    }

    // For longer strings, write contiguous segments and escape only special bytes.
    var i: usize = 0;
    var last: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '"' => {
                if (i > last) try writer.writeAll(s[last..i]);
                try writer.writeAll("\\\"");
                last = i + 1;
            },
            '\\' => {
                if (i > last) try writer.writeAll(s[last..i]);
                try writer.writeAll("\\\\");
                last = i + 1;
            },
            '\n' => {
                if (i > last) try writer.writeAll(s[last..i]);
                try writer.writeAll("\\n");
                last = i + 1;
            },
            '\r' => {
                if (i > last) try writer.writeAll(s[last..i]);
                try writer.writeAll("\\r");
                last = i + 1;
            },
            '\t' => {
                if (i > last) try writer.writeAll(s[last..i]);
                try writer.writeAll("\\t");
                last = i + 1;
            },
            else => {
                if (s[i] < 0x20) {
                    if (i > last) try writer.writeAll(s[last..i]);
                    try writer.print("\\u{x:0>4}", .{@as(u16, s[i])});
                    last = i + 1;
                }
            },
        }
    }
    if (last < s.len) try writer.writeAll(s[last..]);
    try writer.writeByte('"');
}

fn writeAnyValue(writer: anytype, value: anytype) !void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try writer.print("{d}", .{value}),
        .float, .comptime_float => try writer.print("{d}", .{value}),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try writeStringEscaped(writer, value);
            } else if (p.size == .one) {
                const child_info = @typeInfo(p.child);
                if (child_info == .array and child_info.array.child == u8) {
                    try writeStringEscaped(writer, value);
                } else {
                    return error.UnsupportedType;
                }
            } else if (p.size == .slice) {
                try writer.writeByte('[');
                for (value, 0..) |item, i| {
                    if (i > 0) try writer.writeByte(',');
                    try writeAnyValue(writer, item);
                }
                try writer.writeByte(']');
            } else return error.UnsupportedType;
        },
        .optional => {
            if (value == null) {
                try writer.writeAll("null");
            } else {
                try writeAnyValue(writer, value.?);
            }
        },
        .@"enum" => {
            try writeStringEscaped(writer, @tagName(value));
        },
        else => return error.UnsupportedType,
    }
}

// ============================================================================
// Section 12: StringifyOptions + stringify() (public)
// ============================================================================

pub const StringifyOptions = struct {
    indent: usize = 0,
};

pub fn stringify(allocator: std.mem.Allocator, value: anytype, options: StringifyOptions) ![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    // Most signaling JSON payloads are small; reserve upfront to avoid growth churn.
    try list.ensureTotalCapacity(allocator, 256);
    try writeValueIndented(list.writer(allocator), value, options, 0);
    return list.toOwnedSlice(allocator);
}

// ============================================================================
// Section 13: writeValueIndented + writeIndent (private)
// ============================================================================

fn writeValueIndented(writer: anytype, value: anytype, options: StringifyOptions, level: usize) !void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try writer.print("{d}", .{value}),
        .float, .comptime_float => try writer.print("{d}", .{value}),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try writeStringEscaped(writer, value);
            } else if (p.size == .slice) {
                try writer.writeByte('[');
                for (value, 0..) |item, i| {
                    if (i > 0) try writer.writeByte(',');
                    if (options.indent > 0) {
                        try writer.writeByte('\n');
                        try writeIndent(writer, options.indent * (level + 1));
                    }
                    try writeValueIndented(writer, item, options, level + 1);
                }
                if (options.indent > 0 and value.len > 0) {
                    try writer.writeByte('\n');
                    try writeIndent(writer, options.indent * level);
                }
                try writer.writeByte(']');
            } else return error.UnsupportedType;
        },
        .optional => {
            if (value == null) {
                try writer.writeAll("null");
            } else {
                try writeValueIndented(writer, value.?, options, level);
            }
        },
        .@"struct" => |s| {
            try writer.writeByte('{');
            inline for (s.fields, 0..) |f, i| {
                if (i > 0) try writer.writeByte(',');
                if (options.indent > 0) {
                    try writer.writeByte('\n');
                    try writeIndent(writer, options.indent * (level + 1));
                }
                try writeStringEscaped(writer, f.name);
                try writer.writeByte(':');
                if (options.indent > 0) try writer.writeByte(' ');
                try writeValueIndented(writer, @field(value, f.name), options, level + 1);
            }
            if (options.indent > 0 and s.fields.len > 0) {
                try writer.writeByte('\n');
                try writeIndent(writer, options.indent * level);
            }
            try writer.writeByte('}');
        },
        else => return error.UnsupportedType,
    }
}

fn writeIndent(writer: anytype, n: usize) !void {
    if (n <= 16) {
        var i: usize = 0;
        while (i < n) : (i += 1) try writer.writeByte(' ');
        return;
    }
    var pad: [32]u8 = undefined;
    @memset(&pad, ' ');
    var rem = n;
    while (rem > 0) {
        const chunk = @min(rem, pad.len);
        try writer.writeAll(pad[0..chunk]);
        rem -= chunk;
    }
}

// ============================================================================
// Section 14: decode() (public)
// ============================================================================

pub fn decode(comptime T: type, allocator: std.mem.Allocator, input: []const u8) !T {
    if (comptime canUseFastFlatStructDecode(T)) {
        if (try decodeFlatStructFast(T, allocator, input)) |v| return v;
    }
    var doc = try Document.parse(allocator, input, .{});
    defer doc.deinit();
    return decodeValue(T, allocator, doc.root);
}

// ============================================================================
// Section 15: Decode internals (private)
// ============================================================================

fn decodeValue(comptime T: type, allocator: std.mem.Allocator, v: *const Value) !T {
    return switch (@typeInfo(T)) {
        .bool => v.asBool() orelse error.TypeMismatch,
        .int, .comptime_int => blk: {
            const i = v.asInt() orelse return error.TypeMismatch;
            break :blk @as(T, @intCast(i));
        },
        .float, .comptime_float => blk: {
            const f = v.asFloat() orelse return error.TypeMismatch;
            break :blk @as(T, @floatCast(f));
        },
        .pointer => |p| blk: {
            if (p.size == .slice and p.child == u8) {
                const s = v.asString() orelse return error.TypeMismatch;
                const copy = try allocator.alloc(u8, s.len);
                @memcpy(copy, s);
                break :blk copy;
            }
            if (p.size == .slice) {
                if (v.* != .array) return error.TypeMismatch;
                const arr = v.array;
                const out = try allocator.alloc(p.child, arr.len);
                for (arr, 0..) |item, i| out[i] = try decodeValue(p.child, allocator, item);
                break :blk out;
            }
            return error.UnsupportedType;
        },
        .optional => |o| {
            if (v.* == .null_) return null;
            const val = try decodeValue(o.child, allocator, v);
            return val;
        },
        .@"enum" => {
            const s = v.asString() orelse return error.TypeMismatch;
            return std.meta.stringToEnum(T, s) orelse error.InvalidEnum;
        },
        .@"struct" => |s| blk: {
            if (v.* != .object) return error.TypeMismatch;
            var out: T = undefined;
            var selected: [s.fields.len]?*const Value = [_]?*const Value{null} ** s.fields.len;
            // Select only the last value per field, then decode once to avoid repeated work/allocs.
            for (v.object.members) |m| {
                inline for (s.fields, 0..) |f, i| {
                    if (keyMatchesField(m.key, f.name)) {
                        selected[i] = m.value;
                        break;
                    }
                }
            }

            inline for (s.fields, 0..) |f, i| {
                if (selected[i]) |sv| {
                    @field(out, f.name) = try decodeValue(f.type, allocator, sv);
                } else {
                    if (f.default_value_ptr) |d| {
                        @field(out, f.name) = @as(*const f.type, @ptrCast(@alignCast(d))).*;
                    } else {
                        return error.MissingField;
                    }
                }
            }
            break :blk out;
        },
        else => error.UnsupportedType,
    };
}

fn canUseFastFlatStructDecode(comptime T: type) bool {
    const ti = @typeInfo(T);
    if (ti != .@"struct") return false;
    const s = ti.@"struct";
    inline for (s.fields) |f| {
        if (!isFastFieldType(f.type)) return false;
    }
    return true;
}

fn decodeFlatStructFast(comptime T: type, allocator: std.mem.Allocator, input: []const u8) !?T {
    const s = @typeInfo(T).@"struct";
    var fields: [s.fields.len]Field = undefined;
    inline for (s.fields, 0..) |f, i| {
        const ftype = baseFieldType(f.type);
        fields[i] = .{
            .key = f.name,
            .typ = switch (@typeInfo(ftype)) {
                .bool => .boolean,
                .int => .u32, // gated by isFastFieldType
                .pointer => .string, // gated by isFastFieldType
                .@"enum" => .string, // gated by isFastFieldType
                else => unreachable,
            },
        };
    }

    parseFields(input, fields[0..]) catch return null;

    var out: T = undefined;
    inline for (s.fields, 0..) |f, i| {
        if (fields[i].found) {
            switch (@typeInfo(f.type)) {
                .bool => @field(out, f.name) = fields[i].bool_value.?,
                .int => @field(out, f.name) = @as(f.type, @intCast(fields[i].u32_value.?)),
                .pointer => {
                    const src = fields[i].string_value.?;
                    const copy = try allocator.alloc(u8, src.len);
                    @memcpy(copy, src);
                    @field(out, f.name) = copy;
                },
                .@"enum" => {
                    const s_val = fields[i].string_value.?;
                    @field(out, f.name) = std.meta.stringToEnum(f.type, s_val) orelse return null;
                },
                .optional => |o| switch (@typeInfo(o.child)) {
                    .bool => @field(out, f.name) = fields[i].bool_value.?,
                    .int => @field(out, f.name) = @as(o.child, @intCast(fields[i].u32_value.?)),
                    .pointer => {
                        const src = fields[i].string_value.?;
                        const copy = try allocator.alloc(u8, src.len);
                        @memcpy(copy, src);
                        @field(out, f.name) = copy;
                    },
                    .@"enum" => {
                        const s_val = fields[i].string_value.?;
                        const e_val = std.meta.stringToEnum(o.child, s_val) orelse return null;
                        @field(out, f.name) = e_val;
                    },
                    else => unreachable,
                },
                else => unreachable,
            }
        } else {
            if (@typeInfo(f.type) == .optional) {
                @field(out, f.name) = null;
            } else if (f.default_value_ptr) |d| {
                @field(out, f.name) = @as(*const f.type, @ptrCast(@alignCast(d))).*;
            } else {
                return error.MissingField;
            }
        }
    }
    return out;
}

inline fn keyMatchesField(key: []const u8, comptime name: []const u8) bool {
    if (key.len != name.len) return false;
    if (name.len == 0) return true;
    if (key[0] != name[0]) return false;
    return std.mem.eql(u8, key, name);
}

fn baseFieldType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn isFastFieldType(comptime T: type) bool {
    const b = baseFieldType(T);
    return switch (@typeInfo(b)) {
        .bool => true,
        .int => b == u32,
        .pointer => |p| p.size == .slice and p.child == u8,
        .@"enum" => true,
        else => false,
    };
}

// ============================================================================
// Section 16: Tests
// ============================================================================

// --- Tokenizer tests (from json_tokenizer.zig) ---

test "json_tokenizer_scan" {
    var s = Scanner.init("{\"a\":1,\"b\":true,\"c\":[null]}");
    var count: usize = 0;
    while (true) {
        const t = try s.next();
        count += 1;
        if (t.kind == .eof) break;
    }
    try std.testing.expect(count > 5);
}

// --- Parser tests (from json_parser.zig) ---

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

// --- Body / helper tests (from json_helper.zig) ---

test "json_helper_body" {
    var body = try Body.parse(std.testing.allocator, "{\"roomId\":\"x\",\"producerId\":42,\"enabled\":true}");
    defer body.deinit();

    try std.testing.expectEqualStrings("x", body.getString("roomId").?);
    try std.testing.expectEqual(@as(u32, 42), body.getNumberU32("producerId").?);
    try std.testing.expectEqual(true, body.getBool("enabled").?);
}

test "json_helper_parse_fields_fast" {
    var fields = [_]Field{
        .{ .key = "roomId", .typ = .string },
        .{ .key = "producerId", .typ = .u32 },
        .{ .key = "enabled", .typ = .boolean },
    };

    try parseFields("{\"roomId\":\"x\",\"producerId\":42,\"enabled\":true,\"nested\":{\"k\":1}}", fields[0..]);
    try std.testing.expect(fields[0].found);
    try std.testing.expectEqualStrings("x", fields[0].string_value.?);
    try std.testing.expectEqual(@as(u32, 42), fields[1].u32_value.?);
    try std.testing.expectEqual(true, fields[2].bool_value.?);
}

test "json_helper_parse_fields_fast_escaped_string_requires_fallback" {
    var fields = [_]Field{
        .{ .key = "name", .typ = .string },
    };
    try std.testing.expectError(error.FastPathUnsupported, parseFields("{\"name\":\"a\\n\"}", fields[0..]));
}

// --- Writer tests (from json_writer.zig) ---

test "json_writer_indent" {
    const Obj = struct { name: []const u8, enabled: bool, count: u32 };
    const out = try stringify(std.testing.allocator, Obj{ .name = "x", .enabled = true, .count = 2 }, .{ .indent = 2 });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\n") != null);
}

// --- Decode tests (from json_decode.zig) ---

test "json_decode_struct" {
    const Conf = struct {
        name: []u8,
        enabled: bool,
        count: u32,
    };
    const a = std.testing.allocator;
    const c = try decode(Conf, a, "{\"name\":\"room\",\"enabled\":true,\"count\":7}");
    defer a.free(c.name);
    try std.testing.expectEqualStrings("room", c.name);
    try std.testing.expect(c.enabled);
    try std.testing.expectEqual(@as(u32, 7), c.count);
}

test "json_decode_fast_struct_optional_enum" {
    const Mode = enum { audio, video };
    const Conf = struct {
        id: []u8,
        enabled: bool,
        count: u32,
        mode: Mode,
        note: ?[]u8 = null,
        selected: ?Mode = null,
    };

    const a = std.testing.allocator;
    const c = try decode(Conf, a, "{\"id\":\"x\",\"enabled\":true,\"count\":5,\"mode\":\"video\",\"selected\":\"audio\"}");
    defer a.free(c.id);
    if (c.note) |s| a.free(s);
    try std.testing.expectEqual(Mode.video, c.mode);
    try std.testing.expectEqual(Mode.audio, c.selected.?);
    try std.testing.expect(c.note == null);
}

test "json_decode_struct_duplicate_key_last_wins" {
    const Conf = struct {
        name: []u8,
        count: u32,
    };
    const a = std.testing.allocator;
    const c = try decode(Conf, a, "{\"name\":\"a\",\"name\":\"b\",\"count\":1}");
    defer a.free(c.name);
    try std.testing.expectEqualStrings("b", c.name);
}

// --- NEW: parseFast generic tests ---

test "parseFast_generic" {
    // CreateRoom equivalent
    const CreateRoom = struct {
        room_id: ?[]const u8 = null,
    };
    const cr = try parseFast(CreateRoom, "{\"roomId\":\"r1\"}");
    try std.testing.expectEqualStrings("r1", cr.room_id.?);

    // JoinRoom equivalent
    const JoinRoom = struct {
        peer_id: ?[]const u8 = null,
        display_name: ?[]const u8 = null,
    };
    const jr = try parseFast(JoinRoom, "{\"peerId\":\"p1\",\"displayName\":\"n\"}");
    try std.testing.expectEqualStrings("p1", jr.peer_id.?);
    try std.testing.expectEqualStrings("n", jr.display_name.?);

    // UpdatePeer equivalent
    const UpdatePeer = struct {
        display_name: ?[]const u8 = null,
        hand_raised: ?bool = null,
        mic_enabled: ?bool = null,
        cam_enabled: ?bool = null,
    };
    const up = try parseFast(UpdatePeer, "{\"handRaised\":true,\"micEnabled\":false}");
    try std.testing.expectEqual(true, up.hand_raised.?);
    try std.testing.expectEqual(false, up.mic_enabled.?);
    try std.testing.expect(up.display_name == null);
    try std.testing.expect(up.cam_enabled == null);

    // Produce equivalent
    const Produce = struct {
        kind: ?[]const u8 = null,
    };
    const pr = try parseFast(Produce, "{\"kind\":\"video\"}");
    try std.testing.expectEqualStrings("video", pr.kind.?);

    // Consume equivalent
    const Consume = struct {
        producer_id: ?u32 = null,
    };
    const cs = try parseFast(Consume, "{\"producerId\":123}");
    try std.testing.expectEqual(@as(u32, 123), cs.producer_id.?);

    // Empty object
    const empty = try parseFast(CreateRoom, "{}");
    try std.testing.expect(empty.room_id == null);

    // Unknown keys are skipped
    const with_extra = try parseFast(CreateRoom, "{\"extra\":\"ignored\",\"roomId\":\"r2\"}");
    try std.testing.expectEqualStrings("r2", with_extra.room_id.?);
}

// --- NEW: StreamingWriter tests ---

test "streaming_writer_object" {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var sw = StreamingWriter(@TypeOf(fbs.writer())).init(fbs.writer());

    try sw.beginObject();
    try sw.field("name", "alice");
    try sw.field("age", @as(u32, 30));
    try sw.field("active", true);
    try sw.endObject();

    const result = fbs.getWritten();
    try std.testing.expectEqualStrings("{\"name\":\"alice\",\"age\":30,\"active\":true}", result);
}

test "streaming_writer_array" {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var sw = StreamingWriter(@TypeOf(fbs.writer())).init(fbs.writer());

    try sw.beginArray();
    try sw.element(@as(u32, 1));
    try sw.element(@as(u32, 2));
    try sw.element(@as(u32, 3));
    try sw.endArray();

    const result = fbs.getWritten();
    try std.testing.expectEqualStrings("[1,2,3]", result);
}

test "streaming_writer_nested" {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var sw = StreamingWriter(@TypeOf(fbs.writer())).init(fbs.writer());

    try sw.beginObject();
    try sw.field("id", "room1");
    try sw.fieldKey("peers");
    try sw.beginArray();
    try sw.element("alice");
    try sw.element("bob");
    try sw.endArray();
    try sw.endObject();

    const result = fbs.getWritten();
    try std.testing.expectEqualStrings("{\"id\":\"room1\",\"peers\":[\"alice\",\"bob\"]}", result);
}

test "streaming_writer_escaping" {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var sw = StreamingWriter(@TypeOf(fbs.writer())).init(fbs.writer());

    try sw.beginObject();
    try sw.field("msg", "hello\nworld");
    try sw.field("path", "c:\\dir");
    try sw.field("quote", "say \"hi\"");
    try sw.endObject();

    const result = fbs.getWritten();
    try std.testing.expectEqualStrings("{\"msg\":\"hello\\nworld\",\"path\":\"c:\\\\dir\",\"quote\":\"say \\\"hi\\\"\"}", result);
}

test "streaming_writer_field_after_nested" {
    var buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var sw = StreamingWriter(@TypeOf(fbs.writer())).init(fbs.writer());

    try sw.beginObject();
    try sw.field("id", "room1");
    try sw.fieldKey("peers");
    try sw.beginArray();
    try sw.element("alice");
    try sw.endArray();
    try sw.field("count", @as(u32, 5));
    try sw.endObject();

    try std.testing.expectEqualStrings(
        "{\"id\":\"room1\",\"peers\":[\"alice\"],\"count\":5}",
        fbs.getWritten(),
    );
}
