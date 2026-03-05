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

    fn scanKeyword(self: *Scanner, start: usize, comptime suffix: []const u8, kind: TokenKind) !Token {
        if (self.pos + suffix.len > self.input.len) return error.UnexpectedEOF;
        const IntType = std.meta.Int(.unsigned, suffix.len * 8);
        const expected = comptime std.mem.readInt(IntType, suffix[0..suffix.len], .little);
        const actual = std.mem.readInt(IntType, self.input[self.pos..][0..suffix.len], .little);
        if (actual != expected) return error.InvalidToken;
        self.pos += suffix.len;
        return .{ .kind = kind, .start = start, .end = self.pos, .lexeme = self.input[start..self.pos] };
    }

    fn scanStringStrict(self: *Scanner, start: usize) !Token {
        var i = self.pos;
        // SIMD: scan 16 bytes at a time for quote, backslash, or control chars.
        // Resolve exact hit position via @ctz to avoid re-scanning.
        const lanes = 16;
        const Vec = @Vector(lanes, u8);
        while (i + lanes <= self.input.len) {
            const chunk: Vec = self.input[i..][0..lanes].*;
            const has_quote: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '"')));
            const has_bs: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\\')));
            const has_ctrl: @Vector(lanes, bool) = chunk < @as(Vec, @splat(@as(u8, 0x20)));
            const any_special = has_quote | has_bs | has_ctrl;
            if (@reduce(.Or, any_special)) {
                const mask: u16 = @bitCast(@as(@Vector(lanes, u1), @intFromBool(any_special)));
                i += @ctz(mask);
                break;
            }
            i += lanes;
        }
        // Scalar tail — starts at exact first special char (or first unscanned byte).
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
        // SIMD: scan 16 bytes at a time for quote or backslash.
        // Resolve exact hit position via @ctz to avoid re-scanning.
        const lanes = 16;
        const Vec = @Vector(lanes, u8);
        while (i + lanes <= self.input.len) {
            const chunk: Vec = self.input[i..][0..lanes].*;
            const has_quote: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '"')));
            const has_bs: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\\')));
            const special = has_quote | has_bs;
            if (@reduce(.Or, special)) {
                const mask: u16 = @bitCast(@as(@Vector(lanes, u1), @intFromBool(special)));
                i += @ctz(mask);
                break;
            }
            i += lanes;
        }
        // Scalar tail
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
        const lanes = 16;
        const Vec = @Vector(lanes, u8);
        while (i + lanes <= self.input.len) {
            const chunk: Vec = self.input[i..][0..lanes].*;
            const is_sp: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, ' ')));
            const is_nl: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\n')));
            const is_cr: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\r')));
            const is_tab: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\t')));
            if (!@reduce(.And, is_sp | is_nl | is_cr | is_tab)) break;
            i += lanes;
        }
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
    number_int: i64,
    number_float: f64,
    number_raw: []const u8,
    string: []const u8,
    array: []const *Value,
    object: *Object,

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
            .number_int => |i| i,
            .number_float => null,
            .number_raw => |s| std.fmt.parseInt(i64, s, 10) catch null,
            else => null,
        };
    }

    pub fn asFloat(self: *const Value) ?f64 {
        return switch (self.*) {
            .number_int => |i| @floatFromInt(i),
            .number_float => |f| f,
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

        // Pre-allocate arena capacity to fit ValueBlock + ObjectBlock + small slices in one page.
        // For large inputs, use input length (which exceeds the block sizes).
        const prealloc_min = @sizeOf(ValueBlock) + @sizeOf(ObjectBlock) + 2048;
        _ = arena.allocator().alloc(u8, @max(in_bytes.len, prealloc_min)) catch {};
        _ = arena.reset(.retain_capacity);

        var parser = Parser{
            .input = in_bytes,
            .pos = 0,
            .arena = arena.allocator(),
            .options = options,
            .depth = 0,
            .value_block = null,
            .object_block = null,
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
    object_block: ?*ObjectBlock,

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

    // Inline first-byte check: for compact JSON (no whitespace), returns immediately
    // without entering the full scan. Only calls the slow path when whitespace is present.
    inline fn skipWhitespace(self: *Parser) void {
        if (self.pos < self.input.len) {
            switch (self.input[self.pos]) {
                ' ', '\n', '\r', '\t' => {},
                else => return,
            }
        }
        self.skipWhitespaceSlow();
    }

    fn skipWhitespaceSlow(self: *Parser) void {
        var i = self.pos;
        // SIMD: skip 16 whitespace bytes at a time.
        const lanes = 16;
        const Vec = @Vector(lanes, u8);
        while (i + lanes <= self.input.len) {
            const chunk: Vec = self.input[i..][0..lanes].*;
            const is_sp: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, ' ')));
            const is_nl: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\n')));
            const is_cr: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\r')));
            const is_tab: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\t')));
            if (!@reduce(.And, is_sp | is_nl | is_cr | is_tab)) break;
            i += lanes;
        }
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
        const first = self.input[self.pos];
        const negative = first == '-';
        var i = self.pos + @as(usize, @intFromBool(negative));
        if (i >= self.input.len) return error.ExpectedDigit;

        // Fused scan+accumulate: build integer value while scanning digits.
        var acc: u64 = 0;
        var digit_count: usize = 0;
        while (i < self.input.len and self.input[i] >= '0' and self.input[i] <= '9') {
            acc = acc *% 10 +% @as(u64, self.input[i] - '0');
            i += 1;
            digit_count += 1;
        }
        if (digit_count == 0) return error.ExpectedDigit;
        // Leading zero check: "0" is fine, "01" is not.
        if (digit_count > 1 and self.input[i - digit_count] == '0') return error.InvalidNumber;

        // Check for float suffix — also fuse fractional digit accumulation.
        var is_float = false;
        var frac_digits: usize = 0;
        var frac_acc: u64 = 0;
        var has_exponent = false;

        if (i < self.input.len and self.input[i] == '.') {
            is_float = true;
            i += 1;
            if (i >= self.input.len or self.input[i] < '0' or self.input[i] > '9') return error.ExpectedDigit;
            // Accumulate fractional digits (wrapping multiply is safe; only used when total ≤ 18).
            while (i < self.input.len and self.input[i] >= '0' and self.input[i] <= '9') {
                frac_acc = frac_acc *% 10 +% @as(u64, self.input[i] - '0');
                frac_digits += 1;
                i += 1;
            }
        }
        if (i < self.input.len and (self.input[i] == 'e' or self.input[i] == 'E')) {
            is_float = true;
            has_exponent = true;
            i += 1;
            if (i < self.input.len and (self.input[i] == '+' or self.input[i] == '-')) i += 1;
            if (i >= self.input.len or self.input[i] < '0' or self.input[i] > '9') return error.ExpectedDigit;
            while (i < self.input.len and self.input[i] >= '0' and self.input[i] <= '9') i += 1;
        }

        const slice = self.input[start..i];
        self.pos = i;

        switch (self.options.number_mode) {
            .raw => return self.allocValue(.{ .number_raw = slice }),
            .i64 => {
                if (is_float) return error.InvalidNumber;
                const iv = try parseI64Strict(slice);
                return self.allocValue(.{ .number_int = iv });
            },
            .f64 => {
                const fv = try parseFloatFast(slice, negative, acc, digit_count, frac_acc, frac_digits, has_exponent);
                return self.allocValue(.{ .number_float = fv });
            },
            .auto => {
                if (!is_float and digit_count <= 18) {
                    // Fast path: fused accumulator already has the value.
                    if (digit_count <= 9 or acc <= @as(u64, std.math.maxInt(i64))) {
                        const iv: i64 = if (negative) -@as(i64, @intCast(acc)) else @as(i64, @intCast(acc));
                        return self.allocValue(.{ .number_int = iv });
                    }
                    if (parseI64Strict(slice)) |iv| {
                        return self.allocValue(.{ .number_int = iv });
                    } else |_| {
                        const fv = try parseFloatFast(slice, negative, acc, digit_count, frac_acc, frac_digits, has_exponent);
                        return self.allocValue(.{ .number_float = fv });
                    }
                }
                const fv = try parseFloatFast(slice, negative, acc, digit_count, frac_acc, frac_digits, has_exponent);
                return self.allocValue(.{ .number_float = fv });
            },
        }
    }

    fn consumeDigits(self: *Parser) !void {
        var i = self.pos;
        if (i >= self.input.len or self.input[i] < '0' or self.input[i] > '9') return error.ExpectedDigit;
        i += 1;
        while (i < self.input.len and self.input[i] >= '0' and self.input[i] <= '9') i += 1;
        self.pos = i;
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
        // SIMD: scan 16 bytes at a time for quote, backslash, or control chars.
        // On hit, resolve exact position via @ctz; if it's a clean closing quote, return directly.
        const lanes = 16;
        const Vec = @Vector(lanes, u8);
        while (i + lanes <= self.input.len) {
            const chunk: Vec = self.input[i..][0..lanes].*;
            const has_quote: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '"')));
            const has_bs: @Vector(lanes, bool) = chunk == @as(Vec, @splat(@as(u8, '\\')));
            const has_ctrl: @Vector(lanes, bool) = chunk < @as(Vec, @splat(@as(u8, 0x20)));
            const special = has_quote | has_bs | has_ctrl;
            if (@reduce(.Or, special)) {
                const mask: u16 = @bitCast(@as(@Vector(lanes, u1), @intFromBool(special)));
                i += @ctz(mask);
                // Fast exit: if first special char is closing quote and no prior escapes, return slice directly.
                if (self.input[i] == '"' and !has_escape) {
                    self.pos = i + 1;
                    if (self.options.string_mode == .slice_if_possible) return self.input[start..i];
                    return self.unescapeString(self.input[start..i]);
                }
                break;
            }
            i += lanes;
        }
        // Scalar tail — starts at exact first special char position (or first unscanned byte).
        while (i < self.input.len) {
            const c = self.input[i];
            i += 1;
            if (c == '"') {
                self.pos = i;
                const raw = self.input[start .. self.pos - 1];
                if (!has_escape and self.options.string_mode == .slice_if_possible) return raw;
                return self.unescapeString(raw);
            }
            if (c == '\\') {
                has_escape = true;
                if (i < self.input.len) i += 1; // skip escaped char (e.g. \" inside string)
                continue;
            }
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
        self.skipWhitespace();

        if (!self.eof() and self.peek() == ']') {
            _ = self.advance();
            return self.allocValue(.{ .array = &[_]*Value{} });
        }

        // Stack buffer for small arrays.
        var stack_buf: [16]*Value = undefined;
        var count: usize = 0;
        var overflow: std.ArrayListUnmanaged(*Value) = .{};

        while (true) {
            const v = try self.parseValue();
            if (overflow.items.len > 0) {
                try overflow.append(self.arena, v);
            } else if (count < stack_buf.len) {
                stack_buf[count] = v;
                count += 1;
            } else {
                try overflow.ensureTotalCapacity(self.arena, count + 8);
                overflow.appendSliceAssumeCapacity(stack_buf[0..count]);
                try overflow.append(self.arena, v);
            }

            self.skipWhitespace();
            if (self.eof()) return error.UnexpectedEOF;
            if (self.peek() == ']') { _ = self.advance(); break; }
            if (self.peek() != ',') return error.ExpectedComma;
            _ = self.advance();
        }

        const slice = if (overflow.items.len > 0)
            try overflow.toOwnedSlice(self.arena)
        else blk: {
            const s = try self.arena.alloc(*Value, count);
            @memcpy(s, stack_buf[0..count]);
            break :blk s;
        };
        return self.allocValue(.{ .array = slice });
    }

    fn parseObject(self: *Parser) anyerror!*Value {
        _ = self.advance(); // '{'
        self.skipWhitespace();

        if (!self.eof() and self.peek() == '}') {
            _ = self.advance();
            const obj = try self.allocObject(.{ .members = &[_]Member{}, .slots = &[_]u32{}, .mask = 0 });
            return self.allocValue(.{ .object = obj });
        }

        // Stack buffer for small objects (covers ~95% of real-world JSON).
        var stack_buf: [16]Member = undefined;
        var count: usize = 0;
        var overflow: std.ArrayListUnmanaged(Member) = .{};

        var key_index: std.StringHashMapUnmanaged(usize) = .empty;
        var key_index_enabled = false;
        defer key_index.deinit(self.arena);

        const needs_dup_check = self.options.duplicate_keys == .@"error" or self.options.duplicate_keys == .first_wins;

        while (true) {
            self.skipWhitespace();
            if (self.eof() or self.peek() != '"') return error.ExpectedString;
            const key = try self.parseString();

            self.skipWhitespace();
            if (self.eof() or self.advance() != ':') return error.ExpectedColon;

            const value = try self.parseValue();
            const member = Member{ .key = key, .value = value };

            if (needs_dup_check) {
                const current_len = if (overflow.items.len > 0) overflow.items.len else count;
                if (!key_index_enabled and current_len >= 8) {
                    key_index_enabled = true;
                    const items = if (overflow.items.len > 0) overflow.items else stack_buf[0..count];
                    for (items, 0..) |m, idx| {
                        key_index.put(self.arena, m.key, idx) catch {};
                    }
                }

                const found_index = if (key_index_enabled)
                    key_index.get(key)
                else blk: {
                    const items = if (overflow.items.len > 0) overflow.items else stack_buf[0..count];
                    var idx_found: ?usize = null;
                    for (items, 0..) |m, idx| {
                        if (std.mem.eql(u8, m.key, key)) { idx_found = idx; break; }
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
                    if (overflow.items.len > 0) {
                        try overflow.append(self.arena, member);
                    } else if (count < stack_buf.len) {
                        stack_buf[count] = member;
                        count += 1;
                    } else {
                        try overflow.ensureTotalCapacity(self.arena, count + 8);
                        overflow.appendSliceAssumeCapacity(stack_buf[0..count]);
                        try overflow.append(self.arena, member);
                    }
                    if (key_index_enabled) {
                        const new_idx = if (overflow.items.len > 0) overflow.items.len - 1 else count - 1;
                        try key_index.put(self.arena, key, new_idx);
                    }
                }
            } else {
                // allow / last_wins — just append
                if (overflow.items.len > 0) {
                    try overflow.append(self.arena, member);
                } else if (count < stack_buf.len) {
                    stack_buf[count] = member;
                    count += 1;
                } else {
                    try overflow.ensureTotalCapacity(self.arena, count + 8);
                    overflow.appendSliceAssumeCapacity(stack_buf[0..count]);
                    try overflow.append(self.arena, member);
                }
            }

            self.skipWhitespace();
            if (self.eof()) return error.UnexpectedEOF;
            if (self.peek() == '}') { _ = self.advance(); break; }
            if (self.peek() != ',') return error.ExpectedComma;
            _ = self.advance();
        }

        // One final arena copy
        const slice = if (overflow.items.len > 0)
            try overflow.toOwnedSlice(self.arena)
        else blk: {
            const s = try self.arena.alloc(Member, count);
            @memcpy(s, stack_buf[0..count]);
            break :blk s;
        };

        const index = if (slice.len >= self.options.object_index_min_members)
            try buildObjectIndex(self.arena, slice)
        else
            ObjectIndex{ .slots = &[_]u32{}, .mask = 0 };
        const obj = try self.allocObject(.{ .members = slice, .slots = index.slots, .mask = index.mask });
        return self.allocValue(.{ .object = obj });
    }

    fn consumeLiteral(self: *Parser, comptime lit: []const u8) bool {
        if (self.input.len - self.pos < lit.len) return false;
        // Compare as integer — single instruction instead of byte-by-byte.
        const IntType = std.meta.Int(.unsigned, lit.len * 8);
        const expected = comptime std.mem.readInt(IntType, lit[0..lit.len], .little);
        const actual = std.mem.readInt(IntType, self.input[self.pos..][0..lit.len], .little);
        if (actual != expected) return false;
        self.pos += lit.len;
        return true;
    }

    // Inline fast path: check block has room, store directly. Cold slow path allocates new block.
    inline fn allocValue(self: *Parser, v: Value) !*Value {
        const blk = self.value_block orelse return self.allocValueSlow(v);
        if (blk.used >= ValueBlock.capacity) return self.allocValueSlow(v);
        const ptr = &blk.items[blk.used];
        blk.used += 1;
        ptr.* = v;
        return ptr;
    }

    fn allocValueSlow(self: *Parser, v: Value) !*Value {
        const b = try self.arena.create(ValueBlock);
        b.* = .{ .next = self.value_block, .used = 0, .items = undefined };
        self.value_block = b;
        b.items[0] = v;
        b.used = 1;
        return &b.items[0];
    }

    inline fn allocObject(self: *Parser, obj: Object) !*Object {
        const blk = self.object_block orelse return self.allocObjectSlow(obj);
        if (blk.used >= ObjectBlock.capacity) return self.allocObjectSlow(obj);
        const ptr = &blk.items[blk.used];
        blk.used += 1;
        ptr.* = obj;
        return ptr;
    }

    fn allocObjectSlow(self: *Parser, obj: Object) !*Object {
        const b = try self.arena.create(ObjectBlock);
        b.* = .{ .next = self.object_block, .used = 0, .items = undefined };
        self.object_block = b;
        b.items[0] = obj;
        b.used = 1;
        return &b.items[0];
    }
};

const ValueBlock = struct {
    next: ?*ValueBlock,
    used: u16,
    items: [capacity]Value,

    const capacity: u16 = 512;
};

const ObjectBlock = struct {
    next: ?*ObjectBlock,
    used: u16,
    items: [capacity]Object,

    const capacity: u16 = 128;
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

/// Fast float parser: uses pre-accumulated integer+fractional digits to avoid std.fmt.parseFloat
/// for common decimal numbers (no exponent, ≤18 total significant digits).
/// Falls back to std.fmt.parseFloat for edge cases.
fn parseFloatFast(
    slice: []const u8,
    negative: bool,
    int_acc: u64,
    int_digits: usize,
    frac_acc: u64,
    frac_digits: usize,
    has_exponent: bool,
) !f64 {
    // Fast path: simple decimal without exponent, total digits fit in u64 (≤18).
    if (!has_exponent and int_digits + frac_digits <= 18 and frac_digits <= 18) {
        var fv: f64 = @floatFromInt(int_acc);
        if (frac_digits > 0) {
            const frac_f: f64 = @floatFromInt(frac_acc);
            fv += frac_f / pow10f64(frac_digits);
        }
        return if (negative) -fv else fv;
    }
    // Fallback: general-purpose parser.
    return std.fmt.parseFloat(f64, slice);
}

const pow10_table = [_]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,
    1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18,
};

fn pow10f64(exp: usize) f64 {
    if (exp < pow10_table.len) return pow10_table[exp];
    // Should not happen with ≤18 frac digits, but handle gracefully.
    return std.math.pow(f64, 10.0, @floatFromInt(exp));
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

/// Parse JSON into a caller-managed arena — avoids creating/destroying an ArenaAllocator per parse.
/// The caller owns the arena and is responsible for resetting/freeing it.
/// Returns the root Value pointer (allocated in the provided arena).
pub fn parseInto(arena: std.mem.Allocator, input: []const u8, options: ParseOptions) !*Value {
    var parser = Parser{
        .input = input,
        .pos = 0,
        .arena = arena,
        .options = options,
        .depth = 0,
        .value_block = null,
    };
    const root = try parser.parseValue();
    parser.skipWhitespace();
    if (!parser.eof()) return error.TrailingCharacters;
    return root;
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
            .obj = doc.root.object,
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
/// Uses direct byte scanning — no Scanner/Token overhead.
pub fn parseFast(comptime T: type, input: []const u8) FastParseError!T {
    var out: T = .{};
    var pos: usize = 0;
    const len = input.len;

    // Skip to '{'
    while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
    if (pos >= len or input[pos] != '{') return error.ExpectedObject;
    pos += 1;

    // Check empty object
    while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
    if (pos < len and input[pos] == '}') return out;

    while (true) {
        // --- Key ---
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len or input[pos] != '"') return error.ExpectedKey;
        const key_start = pos;
        pos += 1;
        while (pos < len and input[pos] != '"') {
            if (input[pos] == '\\') return error.FastPathUnsupported;
            pos += 1;
        }
        if (pos >= len) return error.UnexpectedEof;
        pos += 1; // skip closing "
        const key_with_quotes = input[key_start..pos];

        // --- Colon ---
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len or input[pos] != ':') return error.ExpectedColon;
        pos += 1;

        // --- Value ---
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len) return error.UnexpectedEof;

        const vb = input[pos];
        if (vb == '"') {
            // String value
            pos += 1;
            const str_start = pos;
            while (pos < len and input[pos] != '"') {
                if (input[pos] == '\\') return error.FastPathUnsupported;
                pos += 1;
            }
            if (pos >= len) return error.UnexpectedEof;
            const str_val = input[str_start..pos];
            pos += 1;
            inline for (@typeInfo(T).@"struct".fields) |field| {
                const json_key = comptime snakeToCamelQuoted(field.name);
                if (key_with_quotes.len == json_key.len and eqlComptime(key_with_quotes, json_key)) {
                    const Inner = @typeInfo(field.type).optional.child;
                    if (@typeInfo(Inner) == .pointer) @field(out, field.name) = str_val;
                }
            }
        } else if ((vb >= '0' and vb <= '9') or vb == '-') {
            // Number value
            const num_start = pos;
            if (vb == '-') pos += 1;
            while (pos < len and input[pos] >= '0' and input[pos] <= '9') pos += 1;
            // Skip fractional/exponent parts
            if (pos < len and input[pos] == '.') {
                pos += 1;
                while (pos < len and input[pos] >= '0' and input[pos] <= '9') pos += 1;
            }
            if (pos < len and (input[pos] == 'e' or input[pos] == 'E')) {
                pos += 1;
                if (pos < len and (input[pos] == '+' or input[pos] == '-')) pos += 1;
                while (pos < len and input[pos] >= '0' and input[pos] <= '9') pos += 1;
            }
            const num_lex = input[num_start..pos];
            inline for (@typeInfo(T).@"struct".fields) |field| {
                const json_key = comptime snakeToCamelQuoted(field.name);
                if (key_with_quotes.len == json_key.len and eqlComptime(key_with_quotes, json_key)) {
                    const Inner = @typeInfo(field.type).optional.child;
                    if (@typeInfo(Inner) == .int) @field(out, field.name) = try parseU32Token(num_lex);
                }
            }
        } else if (vb == 't') {
            if (pos + 4 > len) return error.InvalidJson;
            pos += 4;
            inline for (@typeInfo(T).@"struct".fields) |field| {
                const json_key = comptime snakeToCamelQuoted(field.name);
                if (key_with_quotes.len == json_key.len and eqlComptime(key_with_quotes, json_key)) {
                    const Inner = @typeInfo(field.type).optional.child;
                    if (@typeInfo(Inner) == .bool) @field(out, field.name) = true;
                }
            }
        } else if (vb == 'f') {
            if (pos + 5 > len) return error.InvalidJson;
            pos += 5;
            inline for (@typeInfo(T).@"struct".fields) |field| {
                const json_key = comptime snakeToCamelQuoted(field.name);
                if (key_with_quotes.len == json_key.len and eqlComptime(key_with_quotes, json_key)) {
                    const Inner = @typeInfo(field.type).optional.child;
                    if (@typeInfo(Inner) == .bool) @field(out, field.name) = false;
                }
            }
        } else if (vb == 'n') {
            if (pos + 4 > len) return error.InvalidJson;
            pos += 4;
        } else if (vb == '{' or vb == '[') {
            // Skip nested value
            var depth: usize = 1;
            pos += 1;
            while (pos < len and depth > 0) {
                switch (input[pos]) {
                    '{', '[' => depth += 1,
                    '}', ']' => depth -= 1,
                    '"' => {
                        pos += 1;
                        while (pos < len and input[pos] != '"') {
                            if (input[pos] == '\\') pos += 1;
                            pos += 1;
                        }
                    },
                    else => {},
                }
                pos += 1;
            }
        } else return error.InvalidJson;

        // --- Separator ---
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len) return error.UnexpectedEof;
        if (input[pos] == '}') break;
        if (input[pos] != ',') return error.ExpectedCommaOrEnd;
        pos += 1;
    }
    return out;
}

/// Comptime-optimized string comparison: uses integer compare for short strings.
inline fn eqlComptime(a: []const u8, comptime b: []const u8) bool {
    if (a.len != b.len) return false;
    if (comptime b.len == 0) return true;
    // Integer comparison for strings up to 8 bytes — single compare.
    if (comptime b.len <= 8) {
        const IntType = std.meta.Int(.unsigned, b.len * 8);
        const expected = comptime std.mem.readInt(IntType, b[0..b.len], .little);
        return std.mem.readInt(IntType, a[0..b.len], .little) == expected;
    }
    // Two u64 compares for strings 9-16 bytes.
    if (comptime b.len <= 16) {
        const lo_expected = comptime std.mem.readInt(u64, b[0..8], .little);
        const hi_expected = comptime std.mem.readInt(u64, b[b.len - 8 ..][0..8], .little);
        return std.mem.readInt(u64, a[0..8], .little) == lo_expected and
            std.mem.readInt(u64, a[b.len - 8 ..][0..8], .little) == hi_expected;
    }
    return std.mem.eql(u8, a, b);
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
    var scanner = Scanner.initFast(input);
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
        depth: u6,
        needs_comma: u64,

        const Self = @This();
        const Error = WriterType.Error;

        pub fn init(writer: WriterType) Self {
            return .{
                .inner = writer,
                .depth = 0,
                .needs_comma = 0,
            };
        }

        inline fn writeCommaIfNeeded(self: *Self) Error!void {
            if (self.depth > 0 and (self.needs_comma & (@as(u64, 1) << self.depth) != 0)) {
                try self.inner.writeByte(',');
            }
            if (self.depth > 0) {
                self.needs_comma |= @as(u64, 1) << self.depth;
            }
        }

        pub fn beginObject(self: *Self) !void {
            try self.writeCommaIfNeeded();
            try self.inner.writeByte('{');
            if (self.depth >= 63) return error.MaxDepthExceeded;
            self.depth += 1;
            self.needs_comma &= ~(@as(u64, 1) << self.depth);
        }

        pub fn endObject(self: *Self) Error!void {
            self.depth -= 1;
            try self.inner.writeByte('}');
        }

        pub fn beginArray(self: *Self) !void {
            try self.writeCommaIfNeeded();
            try self.inner.writeByte('[');
            if (self.depth >= 63) return error.MaxDepthExceeded;
            self.depth += 1;
            self.needs_comma &= ~(@as(u64, 1) << self.depth);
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
        pub fn fieldKey(self: *Self, key: []const u8) Error!void {
            try self.writeCommaIfNeeded();
            try writeStringEscaped(self.inner, key);
            try self.inner.writeByte(':');
            // Suppress the comma for the immediately following value.
            if (self.depth > 0) {
                self.needs_comma &= ~(@as(u64, 1) << self.depth);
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

// Escape-sequence lookup table: 0 means no escape needed.
const escape_lut: [256]u8 = blk: {
    var lut = [_]u8{0} ** 256;
    lut['"'] = '"';
    lut['\\'] = '\\';
    lut['\n'] = 'n';
    lut['\r'] = 'r';
    lut['\t'] = 't';
    // Mark remaining control chars (0x00-0x1F) with 1 = needs \uXXXX
    for (0..0x20) |i| {
        if (lut[i] == 0) lut[i] = 1;
    }
    break :blk lut;
};

fn writeStringEscaped(writer: anytype, s: []const u8) !void {
    // Fast path: short clean strings — copy into stack buffer as "string" in one write.
    if (s.len <= 62) {
        var buf: [64]u8 = undefined;
        buf[0] = '"';
        for (s, 1..) |c, j| {
            if (escape_lut[c] != 0) return writeStringEscapedSlow(writer, s);
            buf[j] = c;
        }
        buf[s.len + 1] = '"';
        return writer.writeAll(buf[0 .. s.len + 2]);
    }
    return writeStringEscapedSlow(writer, s);
}

fn writeStringEscapedSlow(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    var last: usize = 0;
    while (i < s.len) : (i += 1) {
        const esc = escape_lut[s[i]];
        if (esc == 0) continue;
        if (i > last) try writer.writeAll(s[last..i]);
        if (esc == 1) {
            const hex = "0123456789abcdef";
            const buf = [6]u8{ '\\', 'u', '0', '0', hex[s[i] >> 4], hex[s[i] & 0xf] };
            try writer.writeAll(&buf);
        } else {
            const buf = [2]u8{ '\\', esc };
            try writer.writeAll(&buf);
        }
        last = i + 1;
    }
    if (last < s.len) try writer.writeAll(s[last..]);
    try writer.writeByte('"');
}

fn writeIntFast(writer: anytype, value: anytype) !void {
    const T = @TypeOf(value);
    const info = @typeInfo(T).int;
    const is_signed = info.signedness == .signed;

    if (is_signed and value < 0) {
        try writer.writeByte('-');
        // Handle min value: can't negate it as same signed type
        const U = std.meta.Int(.unsigned, info.bits);
        const abs: U = @intCast(-(value + 1));
        try writeIntFast(writer, abs + 1);
        return;
    }

    // Convert to u64 for uniform handling
    const v: u64 = @intCast(value);
    if (v < 10) {
        try writer.writeByte(@as(u8, @intCast(v)) + '0');
        return;
    }

    var buf: [20]u8 = undefined;
    var pos: usize = buf.len;
    var n = v;
    while (n > 0) {
        pos -= 1;
        buf[pos] = @as(u8, @intCast(n % 10)) + '0';
        n /= 10;
    }
    try writer.writeAll(buf[pos..]);
}

fn writeAnyValue(writer: anytype, value: anytype) !void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try writeIntFast(writer, value),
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

/// Write JSON directly to a writer — zero allocations.
pub fn stringifyWriter(writer: anytype, value: anytype, options: StringifyOptions) !void {
    try writeValueIndented(writer, value, options, 0);
}

pub fn stringify(allocator: std.mem.Allocator, value: anytype, options: StringifyOptions) ![]u8 {
    // Fast path: try writing to a stack buffer first to avoid growable-list overhead.
    var stack_buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&stack_buf);
    if (writeValueIndented(fbs.writer(), value, options, 0)) {
        const written = fbs.getWritten();
        const result = try allocator.alloc(u8, written.len);
        @memcpy(result, written);
        return result;
    } else |_| {
        // Output exceeded 512 bytes — fall back to growable list.
        var list: std.ArrayListUnmanaged(u8) = .empty;
        errdefer list.deinit(allocator);
        try list.ensureTotalCapacity(allocator, 1024);
        try writeValueIndented(list.writer(allocator), value, options, 0);
        return list.toOwnedSlice(allocator);
    }
}

// ============================================================================
// Section 13: writeValueIndented + writeIndent (private)
// ============================================================================

fn writeValueIndented(writer: anytype, value: anytype, options: StringifyOptions, level: usize) !void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try writeIntFast(writer, value),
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
                // Precompute key prefix at comptime: optional comma + "key":
                const key_prefix = comptime blk: {
                    var prefix: []const u8 = if (i > 0) ",\"" else "\"";
                    prefix = prefix ++ f.name ++ "\":";
                    break :blk prefix;
                };
                if (options.indent > 0) {
                    // With indent: comma is in prefix, then newline+spaces+key+colon+space
                    if (i > 0) try writer.writeByte(',');
                    try writer.writeByte('\n');
                    try writeIndent(writer, options.indent * (level + 1));
                    try writer.writeAll(comptime "\"" ++ f.name ++ "\": ");
                } else {
                    // No indent: single writeAll for comma+key+colon
                    try writer.writeAll(key_prefix);
                }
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

const spaces_64 = [_]u8{' '} ** 64;

fn writeIndent(writer: anytype, n: usize) !void {
    var rem = n;
    while (rem > 0) {
        const chunk = @min(rem, spaces_64.len);
        try writer.writeAll(spaces_64[0..chunk]);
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
    var out: T = undefined;
    var found: [s.fields.len]bool = [_]bool{false} ** s.fields.len;
    // Track allocated strings so we can free on error.
    var alloc_ptrs: [s.fields.len]?[]u8 = [_]?[]u8{null} ** s.fields.len;
    errdefer for (alloc_ptrs) |p| if (p) |buf| allocator.free(buf);

    // Direct byte scanning — no Scanner/Token/Field overhead.
    var pos: usize = 0;
    const len = input.len;

    while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
    if (pos >= len or input[pos] != '{') return null;
    pos += 1;

    while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
    if (pos < len and input[pos] == '}') {
        // Empty object — set defaults
        inline for (s.fields, 0..) |f, i| {
            _ = i;
            if (@typeInfo(f.type) == .optional) {
                @field(out, f.name) = null;
            } else if (f.default_value_ptr) |d| {
                @field(out, f.name) = @as(*const f.type, @ptrCast(@alignCast(d))).*;
            } else return error.MissingField;
        }
        return out;
    }

    while (true) {
        // Key
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len or input[pos] != '"') return null;
        pos += 1;
        const key_start = pos;
        while (pos < len and input[pos] != '"') {
            if (input[pos] == '\\') return null; // bail to DOM path
            pos += 1;
        }
        if (pos >= len) return null;
        const key = input[key_start..pos];
        pos += 1;

        // Colon
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len or input[pos] != ':') return null;
        pos += 1;

        // Value
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len) return null;

        const vb = input[pos];
        if (vb == '"') {
            pos += 1;
            const str_start = pos;
            while (pos < len and input[pos] != '"') {
                if (input[pos] == '\\') return null;
                pos += 1;
            }
            if (pos >= len) return null;
            const str_val = input[str_start..pos];
            pos += 1;
            inline for (s.fields, 0..) |f, fi| {
                if (eqlComptime(key, f.name)) {
                    const ft = @typeInfo(f.type);
                    if (ft == .pointer or (ft == .optional and @typeInfo(ft.optional.child) == .pointer)) {
                        // Free previous allocation for duplicate keys.
                        if (alloc_ptrs[fi]) |prev| allocator.free(prev);
                        const copy = try allocator.alloc(u8, str_val.len);
                        @memcpy(copy, str_val);
                        @field(out, f.name) = copy;
                        alloc_ptrs[fi] = copy;
                        found[fi] = true;
                    } else if (ft == .@"enum" or (ft == .optional and @typeInfo(ft.optional.child) == .@"enum")) {
                        const E = if (ft == .@"enum") f.type else ft.optional.child;
                        const e_val = std.meta.stringToEnum(E, str_val) orelse return null;
                        @field(out, f.name) = e_val;
                        found[fi] = true;
                    }
                }
            }
        } else if ((vb >= '0' and vb <= '9') or vb == '-') {
            const num_start = pos;
            if (vb == '-') pos += 1;
            while (pos < len and input[pos] >= '0' and input[pos] <= '9') pos += 1;
            if (pos < len and input[pos] == '.') { pos += 1; while (pos < len and input[pos] >= '0' and input[pos] <= '9') pos += 1; }
            if (pos < len and (input[pos] == 'e' or input[pos] == 'E')) { pos += 1; if (pos < len and (input[pos] == '+' or input[pos] == '-')) pos += 1; while (pos < len and input[pos] >= '0' and input[pos] <= '9') pos += 1; }
            const num_lex = input[num_start..pos];
            inline for (s.fields, 0..) |f, fi| {
                if (eqlComptime(key, f.name)) {
                    const ft = @typeInfo(f.type);
                    if (ft == .int or (ft == .optional and @typeInfo(ft.optional.child) == .int)) {
                        const IT = if (ft == .int) f.type else ft.optional.child;
                        @field(out, f.name) = @as(IT, @intCast(parseU32Token(num_lex) catch return null));
                        found[fi] = true;
                    }
                }
            }
        } else if (vb == 't') {
            if (pos + 4 > len) return null;
            pos += 4;
            inline for (s.fields, 0..) |f, fi| {
                if (eqlComptime(key, f.name)) {
                    const ft = @typeInfo(f.type);
                    if (ft == .bool or (ft == .optional and @typeInfo(ft.optional.child) == .bool)) {
                        @field(out, f.name) = true;
                        found[fi] = true;
                    }
                }
            }
        } else if (vb == 'f') {
            if (pos + 5 > len) return null;
            pos += 5;
            inline for (s.fields, 0..) |f, fi| {
                if (eqlComptime(key, f.name)) {
                    const ft = @typeInfo(f.type);
                    if (ft == .bool or (ft == .optional and @typeInfo(ft.optional.child) == .bool)) {
                        @field(out, f.name) = false;
                        found[fi] = true;
                    }
                }
            }
        } else if (vb == 'n') {
            if (pos + 4 > len) return null;
            pos += 4;
        } else if (vb == '{' or vb == '[') {
            // Nested value — bail to DOM path for flat-only fast decode.
            return null;
        } else return null;

        // Separator
        while (pos < len and (input[pos] == ' ' or input[pos] == '\t' or input[pos] == '\n' or input[pos] == '\r')) pos += 1;
        if (pos >= len) return null;
        if (input[pos] == '}') break;
        if (input[pos] != ',') return null;
        pos += 1;
    }

    // Fill defaults for unmatched fields
    inline for (s.fields, 0..) |f, fi| {
        if (!found[fi]) {
            if (@typeInfo(f.type) == .optional) {
                @field(out, f.name) = null;
            } else if (f.default_value_ptr) |d| {
                @field(out, f.name) = @as(*const f.type, @ptrCast(@alignCast(d))).*;
            } else return error.MissingField;
        }
    }
    return out;
}

inline fn keyMatchesField(key: []const u8, comptime name: []const u8) bool {
    return eqlComptime(key, name);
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

test "json_parser_escaped_quote_in_string" {
    // Escaped quotes inside strings: \"hello\" should parse as the string: "hello"
    var doc = try Document.parse(std.testing.allocator, "{\"s\":\"he said \\\"hello\\\"\"}", .{});
    defer doc.deinit();
    const s = doc.root.object.get("s").?.asString().?;
    try std.testing.expectEqualStrings("he said \"hello\"", s);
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
