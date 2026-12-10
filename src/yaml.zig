//! A YAML subset parser producing Liquid values, for front matter and
//! `_config.yml`.
//!
//! Supported: block mappings and sequences (nested by indentation), flow
//! sequences and mappings (`[a, b]`, `{a: 1}`), plain, single- and
//! double-quoted scalars (plain scalars may span lines), literal (`|`) and
//! folded (`>`) block scalars, and comments. Plain scalars are typed by the
//! YAML 1.2 core schema: `null`/`~`, `true`/`false`, integers (decimal, `0o`
//! octal, `0x` hex) and floats. YAML 1.1 forms such as `yes`/`no`/`on`/`off`
//! and leading-zero octal stay strings.
//!
//! The parser is strict: anything outside this subset is an error rather than
//! being guessed at. That covers anchors, aliases, tags, directives, complex
//! keys, multi-document streams, duplicate keys and tab indentation. Use
//! `parseDiag` to learn the line and the reason.
const std = @import("std");
const liquid = @import("zliquid");
const Allocator = std.mem.Allocator;
const Value = liquid.Value;

pub const Error = error{ InvalidYaml, OutOfMemory };

/// Where and why parsing failed. `line` counts from 1 in the parsed source.
pub const Diagnostic = struct {
    line: usize = 0,
    message: []const u8 = "",
};

fn setDiag(diag: ?*Diagnostic, line: usize, message: []const u8) error{InvalidYaml} {
    noteDiag(diag, line, message);
    return error.InvalidYaml;
}

/// Record the first failure only: the innermost reason is the useful one.
fn noteDiag(diag: ?*Diagnostic, line: usize, message: []const u8) void {
    if (diag) |d| if (d.message.len == 0) {
        d.line = line;
        d.message = message;
    };
}

/// Why a plain scalar (or key) can't be read, if it starts with an indicator
/// this parser doesn't support. Quote such values to use them as text.
fn unsupportedStart(text: []const u8) ?[]const u8 {
    if (text.len == 0) return null;
    return switch (text[0]) {
        '&' => "anchors are not supported",
        '*' => "aliases are not supported",
        '!' => "tags are not supported",
        '%' => "directives are not supported",
        '@', '`' => "'@' and '`' are reserved in YAML; quote the value",
        '?' => if (text.len == 1 or isSpace(text[1])) "complex keys are not supported" else null,
        else => null,
    };
}

const Line = struct {
    indent: usize,
    /// The line without its indentation (trailing whitespace kept).
    text: []const u8,
    /// The full line.
    raw: []const u8,
    number: usize,
};

const Parser = struct {
    allocator: Allocator,
    lines: []Line,
    pos: usize = 0,
    diag: ?*Diagnostic = null,

    fn fail(self: *Parser, line: usize, comptime fmt: []const u8, args: anytype) Error {
        return setDiag(self.diag, line, try std.fmt.allocPrint(self.allocator, fmt, args));
    }

    /// The next structural line, rejecting tab indentation.
    fn nextLine(self: *Parser) Error!?Line {
        const line = self.peek() orelse return null;
        if (line.text.len > 0 and line.text[0] == '\t') return self.fail(line.number, "tabs are not allowed for indentation", .{});
        return line;
    }

    fn parseDocument(self: *Parser) Error!Value {
        const first = try self.nextLine() orelse return .nil;
        const value = try self.parseNode(first.indent);
        if (try self.nextLine()) |extra| return self.fail(extra.number, "unexpected content", .{});
        return value;
    }

    fn peek(self: *Parser) ?Line {
        self.skipBlank();
        if (self.pos >= self.lines.len) return null;
        return self.lines[self.pos];
    }

    fn skipBlank(self: *Parser) void {
        while (self.pos < self.lines.len) {
            const t = std.mem.trim(u8, self.lines[self.pos].text, " \t\r");
            if (t.len == 0 or t[0] == '#') {
                self.pos += 1;
                continue;
            }
            break;
        }
    }

    /// Parse the block node starting at the next line with exactly `indent`
    /// (or more, for the first line) indentation.
    fn parseNode(self: *Parser, min_indent: usize) Error!Value {
        const line = try self.nextLine() orelse return .nil;
        if (line.indent < min_indent) return .nil;
        if (isSeqItem(line.text)) return self.parseSequence(line.indent);
        if (findMappingColon(line.text) != null) return self.parseMapping(line.indent);
        // A lone scalar (possibly multi-line).
        self.pos += 1;
        return self.parseScalarWithContinuation(std.mem.trim(u8, line.text, " \t\r"), line.indent, line.number);
    }

    fn parseSequence(self: *Parser, indent: usize) Error!Value {
        var items = std.ArrayList(Value).empty;
        while (try self.nextLine()) |line| {
            if (line.indent != indent or !isSeqItem(line.text)) break;
            const rest = std.mem.trimStart(u8, line.text[1..], " ");
            const rest_trim = std.mem.trim(u8, rest, " \t\r");
            if (rest_trim.len == 0) {
                self.pos += 1;
                try items.append(self.allocator, try self.parseNode(indent + 1));
                continue;
            }
            // "- key: value" starts a mapping whose keys are indented to the
            // column after "- ".
            const item_indent = indent + (line.text.len - rest.len);
            if (findMappingColon(rest_trim) != null and !isFlowStart(rest_trim)) {
                // Rewrite this line as the first line of a nested mapping.
                self.lines[self.pos].indent = item_indent;
                self.lines[self.pos].text = rest;
                try items.append(self.allocator, try self.parseMapping(item_indent));
                continue;
            }
            if (isSeqItem(rest_trim)) {
                self.lines[self.pos].indent = item_indent;
                self.lines[self.pos].text = rest;
                try items.append(self.allocator, try self.parseSequence(item_indent));
                continue;
            }
            self.pos += 1;
            try items.append(self.allocator, try self.parseInlineValue(rest_trim, indent, line.number));
        }
        return .{ .array = try items.toOwnedSlice(self.allocator) };
    }

    fn parseMapping(self: *Parser, indent: usize) Error!Value {
        var obj = Value.Object.init(self.allocator);
        while (try self.nextLine()) |line| {
            if (line.indent != indent) {
                if (line.indent > indent) return self.fail(line.number, "unexpected indentation", .{});
                break;
            }
            if (isSeqItem(line.text)) break;
            const colon = findMappingColon(line.text) orelse return self.fail(line.number, "expected 'key: value'", .{});
            const key = try self.parseKey(std.mem.trim(u8, line.text[0..colon], " \t"), line.number);
            if (obj.contains(key)) return self.fail(line.number, "duplicate key '{s}'", .{key});
            const rest = std.mem.trim(u8, line.text[colon + 1 ..], " \t\r");
            self.pos += 1;
            var value: Value = undefined;
            if (rest.len == 0 or rest[0] == '#') {
                // Nested block (a sequence may sit at the key's indentation).
                if (self.peek()) |next| {
                    if (next.indent > indent or (next.indent == indent and isSeqItem(next.text))) {
                        value = try self.parseNode(next.indent);
                    } else value = .nil;
                } else value = .nil;
            } else {
                value = try self.parseInlineValue(rest, indent, line.number);
            }
            try obj.put(key, value);
        }
        return .{ .object = obj };
    }

    fn parseKey(self: *Parser, text: []const u8, line: usize) Error![]const u8 {
        if (text.len >= 2 and (text[0] == '"' or text[0] == '\'')) {
            var end: usize = 0;
            const s = parseQuoted(self.allocator, text, &end) catch |err| {
                if (err == error.InvalidYaml) return self.fail(line, "invalid quoted key", .{});
                return err;
            };
            return s;
        }
        if (unsupportedStart(text)) |why| return self.fail(line, "{s}", .{why});
        return text;
    }

    /// A value after "key:" or "- " on the same line: a quoted or plain scalar
    /// (which may continue on more-indented lines), a flow collection, or a
    /// block scalar header.
    fn parseInlineValue(self: *Parser, text: []const u8, parent_indent: usize, line: usize) Error!Value {
        if (text[0] == '|' or text[0] == '>') return self.parseBlockScalar(text, parent_indent, line);
        if (text[0] == '[' or text[0] == '{') {
            // Flow collections may span lines; join until balanced.
            var buf = std.ArrayList(u8).empty;
            try buf.appendSlice(self.allocator, text);
            while (!flowBalanced(buf.items) and self.pos < self.lines.len) {
                try buf.append(self.allocator, ' ');
                try buf.appendSlice(self.allocator, std.mem.trim(u8, self.lines[self.pos].text, " \t\r"));
                self.pos += 1;
            }
            var fp = FlowParser{ .allocator = self.allocator, .src = buf.items, .diag = self.diag, .line = line };
            const v = try fp.parseValue();
            fp.skipWs();
            if (fp.pos < fp.src.len and fp.src[fp.pos] != '#') return self.fail(line, "unexpected text after flow collection", .{});
            return v;
        }
        if (text[0] == '"' or text[0] == '\'') {
            // Quoted scalars may span lines.
            var buf = std.ArrayList(u8).empty;
            try buf.appendSlice(self.allocator, text);
            var end: usize = 0;
            while (true) {
                if (parseQuoted(self.allocator, buf.items, &end)) |s| {
                    return .{ .string = s };
                } else |err| {
                    if (err != error.InvalidYaml) return err;
                    if (self.pos >= self.lines.len) return self.fail(line, "unterminated quoted string", .{});
                    const next = std.mem.trim(u8, self.lines[self.pos].raw, " \t\r");
                    try buf.append(self.allocator, '\n');
                    try buf.appendSlice(self.allocator, next);
                    self.pos += 1;
                }
            }
        }
        return self.parseScalarWithContinuation(text, parent_indent, line);
    }

    /// A plain scalar, folding continuation lines indented more than
    /// `parent_indent` into it with spaces.
    fn parseScalarWithContinuation(self: *Parser, first: []const u8, parent_indent: usize, line_number: usize) Error!Value {
        if (unsupportedStart(first)) |why| return self.fail(line_number, "{s}", .{why});
        var text = stripComment(first);
        var buf: ?std.ArrayList(u8) = null;
        while (self.pos < self.lines.len) {
            const line = self.lines[self.pos];
            const t = std.mem.trim(u8, line.text, " \t\r");
            if (t.len == 0) {
                // A blank line inside a plain scalar is a newline, if the
                // scalar continues after it.
                var look = self.pos + 1;
                while (look < self.lines.len and std.mem.trim(u8, self.lines[look].text, " \t\r").len == 0) look += 1;
                if (look < self.lines.len and self.lines[look].indent > parent_indent and findMappingColon(self.lines[look].text) == null) {
                    if (buf == null) {
                        buf = .empty;
                        try buf.?.appendSlice(self.allocator, text);
                    }
                    var n = self.pos;
                    while (n < look) : (n += 1) try buf.?.append(self.allocator, '\n');
                    self.pos = look;
                    const lt = stripComment(std.mem.trim(u8, self.lines[look].text, " \t\r"));
                    try buf.?.appendSlice(self.allocator, lt);
                    self.pos += 1;
                    continue;
                }
                break;
            }
            if (line.indent <= parent_indent) break;
            if (t[0] == '#') break;
            if (findMappingColon(t) != null) return self.fail(line.number, "unexpected indentation", .{});
            if (buf == null) {
                buf = .empty;
                try buf.?.appendSlice(self.allocator, text);
            }
            const last = buf.?.items;
            if (last.len > 0 and last[last.len - 1] != '\n') try buf.?.append(self.allocator, ' ');
            try buf.?.appendSlice(self.allocator, stripComment(t));
            self.pos += 1;
        }
        if (buf) |*b| text = b.items;
        return resolvePlain(self.allocator, text);
    }

    fn parseBlockScalar(self: *Parser, header: []const u8, parent_indent: usize, line_number: usize) Error!Value {
        const folded = header[0] == '>';
        var chomp: enum { clip, strip, keep } = .clip;
        const indicators = std.mem.trimEnd(u8, stripComment(header[1..]), " \t");
        for (indicators, 0..) |c, i| switch (c) {
            '-', '+' => {
                if (i > 0) return self.fail(line_number, "invalid block scalar header '{s}'", .{header});
                chomp = if (c == '-') .strip else .keep;
            },
            '1'...'9' => return self.fail(line_number, "block scalar indentation indicators are not supported", .{}),
            else => return self.fail(line_number, "invalid block scalar header '{s}'", .{header}),
        };
        // Collect lines indented more than the parent.
        var block_indent: ?usize = null;
        var lines = std.ArrayList([]const u8).empty;
        while (self.pos < self.lines.len) {
            const line = self.lines[self.pos];
            const blank = std.mem.trim(u8, line.raw, " \t\r").len == 0;
            if (!blank) {
                if (line.indent <= parent_indent) break;
                if (block_indent == null) block_indent = line.indent;
                if (line.indent < block_indent.?) break;
            }
            const bi = block_indent orelse line.indent;
            const content = if (blank) "" else std.mem.trimEnd(u8, line.raw[@min(bi, line.raw.len)..], "\r");
            try lines.append(self.allocator, content);
            self.pos += 1;
        }
        // Trailing blank lines are handled by chomping.
        var trailing: usize = 0;
        while (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
            _ = lines.pop();
            trailing += 1;
        }
        var out = std.ArrayList(u8).empty;
        for (lines.items, 0..) |l, i| {
            if (i > 0) {
                const prev = lines.items[i - 1];
                if (folded and l.len > 0 and prev.len > 0 and l[0] != ' ' and prev[0] != ' ') {
                    try out.append(self.allocator, ' ');
                } else {
                    try out.append(self.allocator, '\n');
                }
            }
            try out.appendSlice(self.allocator, l);
        }
        switch (chomp) {
            .strip => {},
            .clip => if (lines.items.len > 0) try out.append(self.allocator, '\n'),
            .keep => {
                if (lines.items.len > 0) try out.append(self.allocator, '\n');
                for (0..trailing) |_| try out.append(self.allocator, '\n');
            },
        }
        return .{ .string = try out.toOwnedSlice(self.allocator) };
    }
};

fn isSeqItem(text: []const u8) bool {
    return text.len > 0 and text[0] == '-' and (text.len == 1 or text[1] == ' ' or text[1] == '\t' or text[1] == '\r');
}

fn isFlowStart(text: []const u8) bool {
    return text.len > 0 and (text[0] == '[' or text[0] == '{');
}

/// The position of the colon ending a mapping key on this line, if it is a
/// `key: value` line.
fn findMappingColon(text: []const u8) ?usize {
    if (text.len == 0) return null;
    if (text[0] == '"' or text[0] == '\'') {
        const q = text[0];
        var i: usize = 1;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\' and q == '"') {
                i += 1;
                continue;
            }
            if (text[i] == q) {
                if (q == '\'' and i + 1 < text.len and text[i + 1] == '\'') {
                    i += 1;
                    continue;
                }
                break;
            }
        }
        var j = i + 1;
        while (j < text.len and (text[j] == ' ' or text[j] == '\t')) j += 1;
        if (j < text.len and text[j] == ':' and (j + 1 == text.len or isSpace(text[j + 1]))) return j;
        return null;
    }
    if (text[0] == '[' or text[0] == '{' or text[0] == '#') return null;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '#' and i > 0 and isSpace(text[i - 1])) return null;
        if (c == ':' and (i + 1 == text.len or isSpace(text[i + 1]))) return i;
    }
    return null;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn stripComment(text: []const u8) []const u8 {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '#' and (i == 0 or isSpace(text[i - 1]))) return std.mem.trimEnd(u8, text[0..i], " \t");
    }
    return text;
}

fn flowBalanced(s: []const u8) bool {
    var depth: i32 = 0;
    var quote: u8 = 0;
    for (s) |c| {
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '[', '{' => depth += 1,
            ']', '}' => depth -= 1,
            else => {},
        }
    }
    return depth <= 0;
}

/// Parse a quoted scalar at the start of `text`; `end` is set to the index
/// after the closing quote. Folds line breaks as YAML does.
fn parseQuoted(allocator: Allocator, text: []const u8, end: *usize) Error![]const u8 {
    const q = text[0];
    var out = std.ArrayList(u8).empty;
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (q == '\'' and c == '\'') {
            if (i + 1 < text.len and text[i + 1] == '\'') {
                try out.append(allocator, '\'');
                i += 1;
                continue;
            }
            end.* = i + 1;
            return out.toOwnedSlice(allocator);
        }
        if (q == '"' and c == '"') {
            end.* = i + 1;
            return out.toOwnedSlice(allocator);
        }
        if (c == '\n') {
            // Line folding: trailing spaces dropped, a single newline becomes
            // a space, n+1 newlines become n newlines.
            while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) _ = out.pop();
            var newlines: usize = 1;
            while (i + 1 < text.len and text[i + 1] == '\n') : (i += 1) newlines += 1;
            if (newlines == 1) try out.append(allocator, ' ') else for (0..newlines - 1) |_| try out.append(allocator, '\n');
            continue;
        }
        if (q == '"' and c == '\\' and i + 1 < text.len) {
            i += 1;
            switch (text[i]) {
                'n' => try out.append(allocator, '\n'),
                't' => try out.append(allocator, '\t'),
                'r' => try out.append(allocator, '\r'),
                '0' => try out.append(allocator, 0),
                'a' => try out.append(allocator, 7),
                'b' => try out.append(allocator, 8),
                'e' => try out.append(allocator, 27),
                ' ' => try out.append(allocator, ' '),
                '/' => try out.append(allocator, '/'),
                '"' => try out.append(allocator, '"'),
                '\\' => try out.append(allocator, '\\'),
                'x', 'u', 'U' => {
                    const len: usize = switch (text[i]) {
                        'x' => 2,
                        'u' => 4,
                        else => 8,
                    };
                    if (i + len >= text.len) return error.InvalidYaml;
                    const cp = std.fmt.parseInt(u21, text[i + 1 .. i + 1 + len], 16) catch return error.InvalidYaml;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidYaml;
                    try out.appendSlice(allocator, buf[0..n]);
                    i += len;
                },
                '\n' => {},
                else => |e| {
                    try out.append(allocator, '\\');
                    try out.append(allocator, e);
                },
            }
            continue;
        }
        try out.append(allocator, c);
    }
    return error.InvalidYaml;
}

/// Type a plain scalar by the YAML 1.2 core schema.
pub fn resolvePlain(allocator: Allocator, text: []const u8) Error!Value {
    _ = allocator;
    const t = text;
    const nulls = [_][]const u8{ "", "~", "null", "Null", "NULL" };
    const trues = [_][]const u8{ "true", "True", "TRUE" };
    const falses = [_][]const u8{ "false", "False", "FALSE" };
    for (nulls) |w| if (std.mem.eql(u8, t, w)) return .nil;
    for (trues) |w| if (std.mem.eql(u8, t, w)) return .{ .bool = true };
    for (falses) |w| if (std.mem.eql(u8, t, w)) return .{ .bool = false };
    if (parseInt(t)) |n| return .{ .integer = n };
    if (parseFloat(t)) |f| return .{ .float = f };
    return .{ .string = t };
}

fn allIn(s: []const u8, comptime pred: fn (u8) bool) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!pred(c)) return false;
    return true;
}

fn isOctal(c: u8) bool {
    return c >= '0' and c <= '7';
}

/// `[-+]?[0-9]+`, `0o[0-7]+` or `0x[0-9a-fA-F]+`.
fn parseInt(t: []const u8) ?i64 {
    if (t.len > 2 and t[0] == '0' and t[1] == 'o') {
        if (!allIn(t[2..], isOctal)) return null;
        return std.fmt.parseInt(i64, t[2..], 8) catch null;
    }
    if (t.len > 2 and t[0] == '0' and t[1] == 'x') {
        if (!allIn(t[2..], std.ascii.isHex)) return null;
        return std.fmt.parseInt(i64, t[2..], 16) catch null;
    }
    const digits = if (t.len > 0 and (t[0] == '-' or t[0] == '+')) t[1..] else t;
    if (!allIn(digits, std.ascii.isDigit)) return null;
    return std.fmt.parseInt(i64, t, 10) catch null;
}

/// `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`, `[-+]?\.inf` or
/// `\.nan` (in the three letter cases the schema allows).
fn parseFloat(t: []const u8) ?f64 {
    const sign: f64 = if (t.len > 0 and t[0] == '-') -1 else 1;
    const u = if (t.len > 0 and (t[0] == '-' or t[0] == '+')) t[1..] else t;
    for ([_][]const u8{ ".inf", ".Inf", ".INF" }) |w| if (std.mem.eql(u8, u, w)) return sign * std.math.inf(f64);
    for ([_][]const u8{ ".nan", ".NaN", ".NAN" }) |w| if (std.mem.eql(u8, t, w)) return std.math.nan(f64);
    var i: usize = 0;
    var mantissa_digits: usize = 0;
    while (i < u.len and std.ascii.isDigit(u[i])) i += 1;
    mantissa_digits += i;
    if (i < u.len and u[i] == '.') {
        i += 1;
        const fs = i;
        while (i < u.len and std.ascii.isDigit(u[i])) i += 1;
        mantissa_digits += i - fs;
    }
    if (mantissa_digits == 0) return null;
    if (i < u.len and (u[i] == 'e' or u[i] == 'E')) {
        i += 1;
        if (i < u.len and (u[i] == '-' or u[i] == '+')) i += 1;
        const es = i;
        while (i < u.len and std.ascii.isDigit(u[i])) i += 1;
        if (i == es) return null;
    }
    if (i != u.len) return null;
    return std.fmt.parseFloat(f64, t) catch null;
}

const FlowParser = struct {
    allocator: Allocator,
    src: []const u8,
    pos: usize = 0,
    diag: ?*Diagnostic = null,
    line: usize = 0,

    fn fail(self: *FlowParser, comptime fmt: []const u8, args: anytype) Error {
        return setDiag(self.diag, self.line, try std.fmt.allocPrint(self.allocator, fmt, args));
    }

    fn skipWs(self: *FlowParser) void {
        while (self.pos < self.src.len and isSpace(self.src[self.pos])) self.pos += 1;
    }

    fn parseValue(self: *FlowParser) Error!Value {
        self.skipWs();
        if (self.pos >= self.src.len) return .nil;
        const c = self.src[self.pos];
        if (c == '[') {
            self.pos += 1;
            var items = std.ArrayList(Value).empty;
            while (true) {
                self.skipWs();
                if (self.pos >= self.src.len) return self.fail("unterminated flow sequence", .{});
                if (self.src[self.pos] == ']') {
                    self.pos += 1;
                    break;
                }
                try items.append(self.allocator, try self.parseValue());
                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == ',') {
                    self.pos += 1;
                } else if (self.pos < self.src.len and self.src[self.pos] != ']') return self.fail("expected ',' or ']' in flow sequence", .{});
            }
            return .{ .array = try items.toOwnedSlice(self.allocator) };
        }
        if (c == '{') {
            self.pos += 1;
            var obj = Value.Object.init(self.allocator);
            while (true) {
                self.skipWs();
                if (self.pos >= self.src.len) return self.fail("unterminated flow mapping", .{});
                if (self.src[self.pos] == '}') {
                    self.pos += 1;
                    break;
                }
                const key_val = try self.parseScalar(true);
                const key = switch (key_val) {
                    .string => |s| s,
                    else => try key_val.toString(self.allocator),
                };
                if (obj.contains(key)) return self.fail("duplicate key '{s}'", .{key});
                self.skipWs();
                var value: Value = .nil;
                if (self.pos < self.src.len and self.src[self.pos] == ':') {
                    self.pos += 1;
                    value = try self.parseValue();
                }
                try obj.put(key, value);
                self.skipWs();
                if (self.pos < self.src.len and self.src[self.pos] == ',') {
                    self.pos += 1;
                } else if (self.pos < self.src.len and self.src[self.pos] != '}') return self.fail("expected ',' or '}}' in flow mapping", .{});
            }
            return .{ .object = obj };
        }
        return self.parseScalar(false);
    }

    fn parseScalar(self: *FlowParser, is_key: bool) Error!Value {
        self.skipWs();
        const c = self.src[self.pos];
        if (c == '"' or c == '\'') {
            var end: usize = 0;
            const s = parseQuoted(self.allocator, self.src[self.pos..], &end) catch |err| {
                if (err == error.InvalidYaml) return self.fail("invalid quoted string", .{});
                return err;
            };
            self.pos += end;
            return .{ .string = s };
        }
        const start = self.pos;
        while (self.pos < self.src.len) : (self.pos += 1) {
            const ch = self.src[self.pos];
            if (ch == ',' or ch == ']' or ch == '}') break;
            if (ch == ':' and (is_key or self.pos + 1 >= self.src.len or isSpace(self.src[self.pos + 1]))) break;
        }
        const text = std.mem.trim(u8, self.src[start..self.pos], " \t\r\n");
        if (unsupportedStart(text)) |why| return self.fail("{s}", .{why});
        return resolvePlain(self.allocator, text);
    }
};

/// Parse a YAML document into a value (an empty document is nil).
pub fn parse(allocator: Allocator, source: []const u8) Error!Value {
    return parseDiag(allocator, source, null);
}

/// Like `parse`, filling `diag` with the line and reason on failure.
pub fn parseDiag(allocator: Allocator, source: []const u8, diag: ?*Diagnostic) Error!Value {
    var lines = std.ArrayList(Line).empty;
    // A final newline ends the last line; it doesn't start another.
    const src = if (std.mem.endsWith(u8, source, "\n")) source[0 .. source.len - 1] else source;
    var it = std.mem.splitScalar(u8, src, '\n');
    var number: usize = 1;
    var has_content = false;
    while (it.next()) |raw_line| : (number += 1) {
        const raw = std.mem.trimEnd(u8, raw_line, "\r");
        var indent: usize = 0;
        while (indent < raw.len and raw[indent] == ' ') indent += 1;
        const t = std.mem.trimEnd(u8, raw, " \t");
        // A document may start with "---"; a second one is another document.
        if (std.mem.eql(u8, t, "---")) {
            if (has_content) return setDiag(diag, number, "multiple documents are not supported");
            continue;
        }
        if (std.mem.eql(u8, t, "...")) return setDiag(diag, number, "document end markers are not supported");
        if (std.mem.startsWith(u8, raw, "%")) return setDiag(diag, number, "directives are not supported");
        if (std.mem.startsWith(u8, raw, "--- ")) return setDiag(diag, number, "content after '---' is not supported");
        const body = std.mem.trimStart(u8, t, " \t");
        if (body.len > 0 and body[0] != '#') has_content = true;
        try lines.append(allocator, .{ .indent = indent, .text = raw[indent..], .raw = raw, .number = number });
    }
    var p = Parser{ .allocator = allocator, .lines = lines.items, .diag = diag };
    const value = p.parseDocument() catch |err| {
        if (err == error.InvalidYaml) {
            const n = if (lines.items.len == 0) 1 else lines.items[@min(p.pos, lines.items.len - 1)].number;
            noteDiag(diag, n, "invalid YAML");
        }
        return err;
    };
    return value;
}

const testing = std.testing;

fn expectYaml(source: []const u8, expected_inspect: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try parse(arena.allocator(), source);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try v.writeInspect(&out.writer);
    try testing.expectEqualStrings(expected_inspect, out.written());
}

test "yaml - mappings and scalars" {
    try expectYaml("title: Hello\nrating: 4\ndistance: 5.01\npub: true\nnothing:\n", "{\"title\"=>\"Hello\", \"rating\"=>4, \"distance\"=>5.01, \"pub\"=>true, \"nothing\"=>nil}");
    try expectYaml("title: \"A: b\"\nx: 'it''s'\n", "{\"title\"=>\"A: b\", \"x\"=>\"it's\"}");
    try expectYaml("a: b # comment\n", "{\"a\"=>\"b\"}");
}

test "yaml - nested" {
    try expectYaml(
        \\author:
        \\  name: Ada
        \\  twitter: x
        \\social:
        \\  links:
        \\    - https://a
        \\    - https://b
        \\list:
        \\- 1
        \\- two
    , "{\"author\"=>{\"name\"=>\"Ada\", \"twitter\"=>\"x\"}, \"social\"=>{\"links\"=>[\"https://a\", \"https://b\"]}, \"list\"=>[1, \"two\"]}");
    try expectYaml("- a: 1\n  b: 2\n- c\n", "[{\"a\"=>1, \"b\"=>2}, \"c\"]");
}

test "yaml - multi-line and flow" {
    try expectYaml("excerpt: one two\n  three\nb: [1, \"x\", y]\nc: {k: v}\n", "{\"excerpt\"=>\"one two three\", \"b\"=>[1, \"x\", \"y\"], \"c\"=>{\"k\"=>\"v\"}}");
    try expectYaml("t: |\n  a\n  b\nu: >-\n  c\n  d\n", "{\"t\"=>\"a\\nb\\n\", \"u\"=>\"c d\"}");
}

test "yaml - core schema typing" {
    try expectYaml(
        "a: yes\nb: no\nc: on\nd: off\ne: 010\nf: 0o10\ng: 0x1F\nh: 1_000\ni: -5\nj: +5\nk: .5\nl: 1e3\nm: -.inf\nn: ~\no: True\np: 2024-06-10\n",
        "{\"a\"=>\"yes\", \"b\"=>\"no\", \"c\"=>\"on\", \"d\"=>\"off\", \"e\"=>10, \"f\"=>8, \"g\"=>31, \"h\"=>\"1_000\", \"i\"=>-5, \"j\"=>5, \"k\"=>0.5, \"l\"=>1000.0, \"m\"=>-Infinity, \"n\"=>nil, \"o\"=>true, \"p\"=>\"2024-06-10\"}",
    );
}

fn expectYamlError(source: []const u8, line: usize, message: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidYaml, parseDiag(arena.allocator(), source, &diag));
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(line, diag.line);
}

test "yaml - strict errors" {
    try expectYamlError("a: &x 1\nb: *x\n", 1, "anchors are not supported");
    try expectYamlError("a: 1\nb: *x\n", 2, "aliases are not supported");
    try expectYamlError("a: !!str 5\n", 1, "tags are not supported");
    try expectYamlError("list: [1, *x]\n", 1, "aliases are not supported");
    try expectYamlError("%YAML 1.2\n---\na: 1\n", 1, "directives are not supported");
    try expectYamlError("a: 1\n---\nb: 2\n", 2, "multiple documents are not supported");
    try expectYamlError("a: 1\n...\n", 2, "document end markers are not supported");
    try expectYamlError("? a\n: 1\n", 1, "complex keys are not supported");
    try expectYamlError("a: 1\nb: 2\na: 3\n", 3, "duplicate key 'a'");
    try expectYamlError("c: {k: 1, k: 2}\n", 1, "duplicate key 'k'");
    try expectYamlError("a:\n\tb: 1\n", 2, "tabs are not allowed for indentation");
    try expectYamlError("a: 1\n  b: 2\n", 2, "unexpected indentation");
    try expectYamlError("a: 1\njust text\n", 2, "expected 'key: value'");
    try expectYamlError("a: \"open\n", 1, "unterminated quoted string");
    try expectYamlError("a: [1, 2\n", 1, "unterminated flow sequence");
    try expectYamlError("a: [[1] 2]\n", 1, "expected ',' or ']' in flow sequence");
    try expectYamlError("a: [1] x\n", 1, "unexpected text after flow collection");
    try expectYamlError("a: |2\n   x\n", 1, "block scalar indentation indicators are not supported");
    try expectYamlError("a: @x\n", 1, "'@' and '`' are reserved in YAML; quote the value");
}

test "yaml - leading document marker and quoted indicators" {
    try expectYaml("---\na: \"*not an alias\"\nb: '&ok'\nc: a&b\nd: |+\n  x\n\n", "{\"a\"=>\"*not an alias\", \"b\"=>\"&ok\", \"c\"=>\"a&b\", \"d\"=>\"x\\n\\n\"}");
}
