//! Small helpers shared by the core and plugins: Jekyll-compatible URL
//! escaping, slugs, dates and HTML escaping.
const std = @import("std");
const liquid = @import("zliquid");
const Allocator = std.mem.Allocator;

pub const Time = liquid.date.Time;

/// Jekyll's `URL.escape_path`: percent-encode a path, keeping the characters
/// allowed unescaped in a URI path.
pub fn escapePath(allocator: Allocator, path: []const u8) ![]const u8 {
    var plain = true;
    for (path) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '/' or c == '-')) {
            plain = false;
            break;
        }
    }
    if (plain) return path;
    var out = std.ArrayList(u8).empty;
    for (path) |c| {
        const keep = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~!$&'()*+,;=:@/%", c) != null;
        if (keep) {
            try out.append(allocator, c);
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Jekyll's `URL.unescape_path`.
pub fn unescapePath(allocator: Allocator, path: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, path, '%') == null) return path;
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '%' and i + 2 < path.len) {
            if (std.fmt.parseInt(u8, path[i + 1 .. i + 3], 16)) |b| {
                try out.append(allocator, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(allocator, path[i]);
    }
    return out.toOwnedSlice(allocator);
}

/// Jekyll's `URL#sanitize_url`: prefix a slash, turn ".." into "/", drop
/// "./" and squeeze repeated slashes.
pub fn sanitizeUrl(allocator: Allocator, url: []const u8) ![]const u8 {
    var s = std.ArrayList(u8).empty;
    try s.append(allocator, '/');
    var i: usize = 0;
    while (i < url.len) : (i += 1) {
        if (url[i] == '.' and i + 1 < url.len and url[i + 1] == '.') {
            try s.append(allocator, '/');
            i += 1;
            continue;
        }
        try s.append(allocator, url[i]);
    }
    // Remove "./"
    var t = std.ArrayList(u8).empty;
    i = 0;
    while (i < s.items.len) : (i += 1) {
        if (s.items[i] == '.' and i + 1 < s.items.len and s.items[i + 1] == '/') {
            i += 1;
            continue;
        }
        try t.append(allocator, s.items[i]);
    }
    // Squeeze slashes
    var out = std.ArrayList(u8).empty;
    for (t.items) |c| {
        if (c == '/' and out.items.len > 0 and out.items[out.items.len - 1] == '/') continue;
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

pub const SlugMode = enum { raw, default, pretty, ascii };

/// Jekyll's `Utils.slugify` (without the latin transliteration mode).
pub fn slugify(allocator: Allocator, s: []const u8, mode: SlugMode, cased: bool) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    var in_run = false;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const ch = s[i..@min(s.len, i + len)];
        const keep = switch (mode) {
            .raw => !(ch.len == 1 and std.ascii.isWhitespace(ch[0])),
            .ascii => ch.len == 1 and std.ascii.isAlphanumeric(ch[0]),
            .default => ch.len > 1 or std.ascii.isAlphanumeric(ch[0]),
            .pretty => ch.len > 1 or std.ascii.isAlphanumeric(ch[0]) or std.mem.indexOfScalar(u8, "._~!$&'()+,;=@", ch[0]) != null,
        };
        if (keep) {
            for (ch) |b| try out.append(allocator, if (cased) b else std.ascii.toLower(b));
            in_run = false;
        } else if (!in_run) {
            try out.append(allocator, '-');
            in_run = true;
        }
        i += ch.len;
    }
    var r = out.items;
    if (r.len > 0 and r[0] == '-') r = r[1..];
    if (r.len > 0 and r[r.len - 1] == '-') r = r[0 .. r.len - 1];
    return r;
}

/// Jekyll's `Utils.titleize_slug`: "my-post" -> "My Post".
pub fn titleizeSlug(allocator: Allocator, slug: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var it = std.mem.splitScalar(u8, slug, '-');
    var first = true;
    while (it.next()) |word| {
        if (!first) try out.append(allocator, ' ');
        first = false;
        for (word, 0..) |c, j| try out.append(allocator, if (j == 0) std.ascii.toUpper(c) else std.ascii.toLower(c));
    }
    return out.toOwnedSlice(allocator);
}

/// Ruby's `Time#to_s`: "2023-06-11 00:00:00 +0000".
pub fn formatTime(allocator: Allocator, t: Time) ![]const u8 {
    return liquid.date.strftime(allocator, t, "%Y-%m-%d %H:%M:%S %z");
}

/// Parse a date as Jekyll's `Utils.parse_date` does (Ruby's `Time.parse`).
pub fn parseTime(s: []const u8, now: i64) ?Time {
    return liquid.date.parse(s, now);
}

/// Escape &, <, >, " and ' as CGI.escapeHTML does.
pub fn escapeHtml(allocator: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        '"' => try out.appendSlice(allocator, "&quot;"),
        '\'' => try out.appendSlice(allocator, "&#39;"),
        else => try out.append(allocator, c),
    };
    return out.toOwnedSlice(allocator);
}

/// File.fnmatch-like matching with `*` and `?` (no FNM_PATHNAME).
pub fn fnmatch(pattern: []const u8, name: []const u8) bool {
    if (pattern.len == 0) return name.len == 0;
    switch (pattern[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= name.len) : (i += 1) {
                if (fnmatch(pattern[1..], name[i..])) return true;
            }
            return false;
        },
        '?' => return name.len > 0 and fnmatch(pattern[1..], name[1..]),
        else => return name.len > 0 and name[0] == pattern[0] and fnmatch(pattern[1..], name[1..]),
    }
}

test "escapePath" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/a/b-c.html", try escapePath(a, "/a/b-c.html"));
    try std.testing.expectEqualStrings("/x-(y,-%231;-z,-%231)/", try escapePath(a, "/x-(y,-#1;-z,-#1)/"));
    try std.testing.expectEqualStrings("/The-Handmaid%E2%80%99s", try escapePath(a, "/The-Handmaid\u{2019}s"));
    try std.testing.expectEqualStrings("/a b", try unescapePath(a, "/a%20b"));
}

test "sanitizeUrl and slugify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/aboutme/", try sanitizeUrl(a, "//aboutme/"));
    try std.testing.expectEqualStrings("Zipline!", try slugify(a, "Zipline!", .pretty, true));
    try std.testing.expectEqualStrings("hello-world", try slugify(a, "Hello, World", .default, false));
    try std.testing.expectEqualStrings("My Post", try titleizeSlug(a, "my-post"));
}

/// Liquid's `strip_html`: remove scripts, styles, comments and tags.
pub fn stripHtml(allocator: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '<') {
            const rest = s[i..];
            const blocks = [_]struct { []const u8, []const u8 }{ .{ "<script", "</script>" }, .{ "<!--", "-->" }, .{ "<style", "</style>" } };
            var skipped = false;
            for (blocks) |b| {
                if (rest.len >= b[0].len and std.ascii.eqlIgnoreCase(rest[0..b[0].len], b[0])) {
                    if (indexOfIgnoreCase(rest, b[1])) |end| {
                        i += end + b[1].len;
                        skipped = true;
                        break;
                    }
                }
            }
            if (skipped) continue;
            if (std.mem.indexOfScalarPos(u8, s, i + 1, '>')) |end| {
                i = end + 1;
                continue;
            }
        }
        try out.append(allocator, s[i]);
        i += 1;
    }
    return out.items;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Liquid's `escape_once`: escape HTML, leaving existing entities alone.
pub fn escapeOnce(allocator: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            '&' => {
                // &(?!([a-zA-Z]+|(#\d+));)
                var j = i + 1;
                if (j < s.len and s[j] == '#') {
                    j += 1;
                    const start = j;
                    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
                    if (j > start and j < s.len and s[j] == ';') {
                        try out.append(allocator, '&');
                        continue;
                    }
                } else {
                    const start = j;
                    while (j < s.len and std.ascii.isAlphabetic(s[j])) j += 1;
                    if (j > start and j < s.len and s[j] == ';') {
                        try out.append(allocator, '&');
                        continue;
                    }
                }
                try out.appendSlice(allocator, "&amp;");
            },
            else => try out.append(allocator, c),
        }
    }
    return out.items;
}

/// `value.key` for objects and drops (nil otherwise).
pub fn get(allocator: Allocator, v: ?liquid.Value, key: []const u8) !?liquid.Value {
    const val = v orelse return null;
    return switch (val) {
        .object => |o| o.get(key),
        .drop => |d| try d.property(allocator, key),
        else => null,
    };
}

/// Like `get`, but nil and missing are both null.
pub fn present(allocator: Allocator, v: ?liquid.Value, key: []const u8) !?liquid.Value {
    const r = try get(allocator, v, key) orelse return null;
    return if (r == .nil) null else r;
}

/// A value's string form, or null for nil/missing.
pub fn string(allocator: Allocator, v: ?liquid.Value) !?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .nil => null,
        .string => |s| s,
        else => try val.toString(allocator),
    };
}

test "stripHtml and escapeOnce" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a b", try stripHtml(a, "<p>a <!-- x --><b>b</b></p>"));
    try std.testing.expectEqualStrings("&amp; &amp; &#39; &lt;", try escapeOnce(a, "& &amp; ' <"));
}

/// Line `line` of `text` (1-based) with a caret under `column` (1-based,
/// in code points; 0 for none), numbered as `number`:
///
///    12 | {{ page.title | frob }}
///       |                 ^
///
/// Long lines are cut down to the part around the column.
pub fn templateSnippet(a: Allocator, text: []const u8, line: u32, column: u32, number: u32) ![]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var i: u32 = 1;
    var content: []const u8 = "";
    while (lines.next()) |l| : (i += 1) {
        if (i == line) {
            content = std.mem.trimEnd(u8, l, "\r");
            break;
        }
    } else return "";
    // The byte offset of the column.
    var col_byte: usize = 0;
    if (column > 0) {
        var it = std.unicode.Utf8View.initUnchecked(content).iterator();
        var c: u32 = 1;
        while (c < column) : (c += 1) {
            if (it.nextCodepointSlice() == null) break;
        }
        col_byte = it.i;
    }
    // Keep about 100 bytes, starting a little before the column.
    const window = 100;
    var start: usize = 0;
    if (content.len > window and col_byte > 40) start = col_byte - 40;
    while (start > 0 and start < content.len and (content[start] & 0xC0) == 0x80) start -= 1;
    var end = @min(content.len, start + window);
    while (end < content.len and (content[end] & 0xC0) == 0x80) end += 1;
    const prefix: []const u8 = if (start > 0) "..." else "";
    const suffix: []const u8 = if (end < content.len) "..." else "";

    var out = std.ArrayList(u8).empty;
    const num = try std.fmt.allocPrint(a, "{d}", .{number});
    try out.print(a, " {s} | {s}{s}{s}\n", .{ num, prefix, content[start..end], suffix });
    if (column > 0 and col_byte >= start) {
        try out.append(a, ' ');
        try out.appendNTimes(a, ' ', num.len);
        try out.appendSlice(a, " | ");
        try out.appendNTimes(a, ' ', prefix.len);
        // Tabs stay tabs, so the caret lines up.
        var it = std.unicode.Utf8View.initUnchecked(content[start..col_byte]).iterator();
        while (it.nextCodepointSlice()) |cp| try out.append(a, if (cp[0] == '\t') '\t' else ' ');
        try out.appendSlice(a, "^\n");
    }
    return out.items;
}

test templateSnippet {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        " 12 | b {{ x }}\n    |   ^\n",
        try templateSnippet(a, "a\nb {{ x }}\nc", 2, 3, 12),
    );
    try std.testing.expectEqualStrings(
        " 1 | \té {%\n   | \t  ^\n",
        try templateSnippet(a, "\té {%", 1, 4, 1),
    );
}
