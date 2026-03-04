const std = @import("std");
const jp = @import("json_parser.zig");
const jt = @import("json_tokenizer.zig");

pub const Body = struct {
	doc: jp.Document,
	obj: *const jp.Object,

	pub fn parse(allocator: std.mem.Allocator, input: []const u8) !Body {
		var doc = try jp.Document.parse(allocator, input, .{});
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

pub const FieldType = enum {
	string,
	u32,
	boolean,
};

pub const Field = struct {
	key: []const u8,
	typ: FieldType,
	found: bool = false,
	string_value: ?[]const u8 = null,
	u32_value: ?u32 = null,
	bool_value: ?bool = null,
};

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

pub const CreateRoomFast = struct {
	room_id: ?[]const u8 = null,
};

pub const JoinRoomFast = struct {
	peer_id: ?[]const u8 = null,
	display_name: ?[]const u8 = null,
};

pub const UpdatePeerFast = struct {
	display_name: ?[]const u8 = null,
	hand_raised: ?bool = null,
	mic_enabled: ?bool = null,
	cam_enabled: ?bool = null,
};

pub const ProduceFast = struct {
	kind: ?[]const u8 = null,
};

pub const ConsumeFast = struct {
	producer_id: ?u32 = null,
};

/// Zero-allocation parser for flat JSON objects. Unknown keys are skipped, including nested values.
/// String values must be unescaped for fast-path use; escaped strings trigger `error.FastPathUnsupported`.
pub fn parseFields(input: []const u8, fields: []Field) FastParseError!void {
	var visitor = ParseFieldsVisitor{ .fields = fields };
	try iterateTopLevelFields(input, &visitor);
}

pub fn parseCreateRoomFast(input: []const u8) FastParseError!CreateRoomFast {
	var out = CreateRoomFast{};
	var scanner = jt.Scanner.init(input);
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

		if (std.mem.eql(u8, key_lex, "\"roomId\"")) {
			if (val_tok.kind != .string) return error.InvalidFieldType;
			out.room_id = try parseStringTokenFast(val_tok);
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

pub fn parseJoinRoomFast(input: []const u8) FastParseError!JoinRoomFast {
	var out = JoinRoomFast{};
	var scanner = jt.Scanner.init(input);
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

		if (std.mem.eql(u8, key_lex, "\"peerId\"")) {
			if (val_tok.kind != .string) return error.InvalidFieldType;
			out.peer_id = try parseStringTokenFast(val_tok);
		} else if (std.mem.eql(u8, key_lex, "\"displayName\"")) {
			if (val_tok.kind != .string) return error.InvalidFieldType;
			out.display_name = try parseStringTokenFast(val_tok);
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

pub fn parseUpdatePeerFast(input: []const u8) FastParseError!UpdatePeerFast {
	var out = UpdatePeerFast{};
	var scanner = jt.Scanner.init(input);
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

		if (std.mem.eql(u8, key_lex, "\"displayName\"")) {
			if (val_tok.kind != .string) return error.InvalidFieldType;
			out.display_name = try parseStringTokenFast(val_tok);
		} else if (std.mem.eql(u8, key_lex, "\"handRaised\"")) {
			out.hand_raised = try parseBoolToken(val_tok);
		} else if (std.mem.eql(u8, key_lex, "\"micEnabled\"")) {
			out.mic_enabled = try parseBoolToken(val_tok);
		} else if (std.mem.eql(u8, key_lex, "\"camEnabled\"")) {
			out.cam_enabled = try parseBoolToken(val_tok);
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

pub fn parseProduceFast(input: []const u8) FastParseError!ProduceFast {
	var out = ProduceFast{};
	var scanner = jt.Scanner.init(input);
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

		if (std.mem.eql(u8, key_lex, "\"kind\"")) {
			if (val_tok.kind != .string) return error.InvalidFieldType;
			out.kind = try parseStringTokenFast(val_tok);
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

pub fn parseConsumeFast(input: []const u8) FastParseError!ConsumeFast {
	var out = ConsumeFast{};
	var scanner = jt.Scanner.init(input);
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

		if (std.mem.eql(u8, key_lex, "\"producerId\"")) {
			if (val_tok.kind != .number) return error.InvalidFieldType;
			out.producer_id = try parseU32Token(val_tok.lexeme);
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

fn iterateTopLevelFields(input: []const u8, visitor: anytype) FastParseError!void {
	var scanner = jt.Scanner.init(input);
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
	fn onField(self: *@This(), key: []const u8, tok: jt.Token) FastParseError!void {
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

fn assignField(field: *Field, tok: jt.Token) FastParseError!void {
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

fn parseStringTokenFast(tok: jt.Token) FastParseError![]const u8 {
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

fn parseBoolToken(tok: jt.Token) FastParseError!bool {
	return switch (tok.kind) {
		.true_ => true,
		.false_ => false,
		else => error.InvalidFieldType,
	};
}

fn skipNestedValue(scanner: *jt.Scanner, first: jt.Token) FastParseError!void {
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

test "json_helper_specialized_fast_parsers" {
	const c = try parseCreateRoomFast("{\"roomId\":\"r1\"}");
	try std.testing.expectEqualStrings("r1", c.room_id.?);

	const j = try parseJoinRoomFast("{\"peerId\":\"p1\",\"displayName\":\"n\"}");
	try std.testing.expectEqualStrings("p1", j.peer_id.?);
	try std.testing.expectEqualStrings("n", j.display_name.?);

	const u = try parseUpdatePeerFast("{\"handRaised\":true,\"micEnabled\":false}");
	try std.testing.expectEqual(true, u.hand_raised.?);
	try std.testing.expectEqual(false, u.mic_enabled.?);

	const p = try parseProduceFast("{\"kind\":\"video\"}");
	try std.testing.expectEqualStrings("video", p.kind.?);

	const cs = try parseConsumeFast("{\"producerId\":123}");
	try std.testing.expectEqual(@as(u32, 123), cs.producer_id.?);
}
