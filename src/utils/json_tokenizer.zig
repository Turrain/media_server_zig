const std = @import("std");

pub const TokenKind = enum {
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

pub const Token = struct {
	kind: TokenKind,
	start: usize,
	end: usize,
	lexeme: []const u8,
};

pub const ScanMode = enum {
	strict,
	fast_trusted,
};

pub const Scanner = struct {
	input: []const u8,
	pos: usize,
	mode: ScanMode,

	pub fn init(input: []const u8) Scanner {
		return .{ .input = input, .pos = 0, .mode = .strict };
	}

	pub fn initFast(input: []const u8) Scanner {
		return .{ .input = input, .pos = 0, .mode = .fast_trusted };
	}

	pub fn next(self: *Scanner) !Token {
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
