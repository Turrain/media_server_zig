const std = @import("std");
const tok = @import("json_tokenizer.zig");

pub fn parse(input: []const u8, handler: anytype) !void {
    var scanner = tok.Scanner.init(input);
    return parseWithScanner(&scanner, handler);
}

pub fn parseFast(input: []const u8, handler: anytype) !void {
    var scanner = tok.Scanner.initFast(input);
    return parseWithScanner(&scanner, handler);
}

fn parseWithScanner(scanner: *tok.Scanner, handler: anytype) !void {
    var p = SaxParser(@TypeOf(handler)){
        .scanner = scanner,
        .handler = handler,
        .curr = undefined,
    };
    try p.advance();
    try p.parseValue();
    if (p.curr.kind != .eof) return error.TrailingCharacters;
}

fn SaxParser(comptime H: type) type {
    const DeclT = switch (@typeInfo(H)) {
        .pointer => |p| p.child,
        else => H,
    };
    const has_on_null = @hasDecl(DeclT, "onNull");
    const has_on_bool = @hasDecl(DeclT, "onBool");
    const has_on_number = @hasDecl(DeclT, "onNumber");
    const has_on_string = @hasDecl(DeclT, "onString");
    const has_on_array_start = @hasDecl(DeclT, "onArrayStart");
    const has_on_array_end = @hasDecl(DeclT, "onArrayEnd");
    const has_on_object_start = @hasDecl(DeclT, "onObjectStart");
    const has_on_object_end = @hasDecl(DeclT, "onObjectEnd");
    const has_on_key = @hasDecl(DeclT, "onKey");

    return struct {
        scanner: *tok.Scanner,
        handler: H,
        curr: tok.Token,

        fn advance(self: *@This()) !void {
            self.curr = try self.scanner.next();
        }

        fn parseValue(self: *@This()) anyerror!void {
            switch (self.curr.kind) {
                .null_ => {
                    if (comptime has_on_null) try self.handler.onNull();
                    try self.advance();
                },
                .true_ => {
                    if (comptime has_on_bool) try self.handler.onBool(true);
                    try self.advance();
                },
                .false_ => {
                    if (comptime has_on_bool) try self.handler.onBool(false);
                    try self.advance();
                },
                .number => {
                    if (comptime has_on_number) try self.handler.onNumber(self.curr.lexeme);
                    try self.advance();
                },
                .string => {
                    if (comptime has_on_string) try self.handler.onString(self.curr.lexeme);
                    try self.advance();
                },
                .l_bracket => try self.parseArray(),
                .l_brace => try self.parseObject(),
                else => return error.InvalidValue,
            }
        }

        fn parseArray(self: *@This()) anyerror!void {
            if (comptime has_on_array_start) try self.handler.onArrayStart();
            try self.advance();
            if (self.curr.kind == .r_bracket) {
                if (comptime has_on_array_end) try self.handler.onArrayEnd();
                try self.advance();
                return;
            }
            while (true) {
                try self.parseValue();
                if (self.curr.kind == .r_bracket) break;
                if (self.curr.kind != .comma) return error.ExpectedComma;
                try self.advance();
            }
            if (comptime has_on_array_end) try self.handler.onArrayEnd();
            try self.advance();
        }

        fn parseObject(self: *@This()) anyerror!void {
            if (comptime has_on_object_start) try self.handler.onObjectStart();
            try self.advance();
            if (self.curr.kind == .r_brace) {
                if (comptime has_on_object_end) try self.handler.onObjectEnd();
                try self.advance();
                return;
            }
            while (true) {
                if (self.curr.kind != .string) return error.ExpectedString;
                if (comptime has_on_key) try self.handler.onKey(self.curr.lexeme);
                try self.advance();
                if (self.curr.kind != .colon) return error.ExpectedColon;
                try self.advance();
                try self.parseValue();
                if (self.curr.kind == .r_brace) break;
                if (self.curr.kind != .comma) return error.ExpectedComma;
                try self.advance();
            }
            if (comptime has_on_object_end) try self.handler.onObjectEnd();
            try self.advance();
        }
    };
}

test "json_sax_parse" {
    const Handler = struct {
        count: usize = 0,
        pub fn onObjectStart(self: *@This()) !void { self.count += 1; }
        pub fn onArrayStart(self: *@This()) !void { self.count += 1; }
        pub fn onString(self: *@This(), _: []const u8) !void { self.count += 1; }
    };
    var h = Handler{};
    try parse("{\"a\":\"x\",\"b\":[\"y\"]}", &h);
    try std.testing.expect(h.count >= 3);
}
