//! Broken-link checking: every `href` and `src` in the site's HTML output
//! that points into the site (relative, root-relative, or absolute under
//! `site.url`) must lead to a page or file the build writes, and a
//! `#fragment` to an element with that id (or an `<a name>`). External links
//! are not checked.
const std = @import("std");
const site_mod = @import("site.zig");
const util = @import("util.zig");
const Site = site_mod.Site;
const Allocator = std.mem.Allocator;

pub const Broken = struct {
    /// The page the link is on (its source path).
    page: []const u8,
    /// The link as written.
    link: []const u8,
    /// Why it is broken.
    reason: Reason,

    pub const Reason = enum { missing, fragment };
};

const Output = struct {
    /// The HTML, for finding ids; null for other files.
    html: ?[]const u8,
    ids: ?std.StringHashMapUnmanaged(void) = null,
};

const Checker = struct {
    a: Allocator,
    site: *Site,
    /// Every written file, by its path under the destination ("/a/index.html").
    outputs: std.StringHashMapUnmanaged(Output) = .empty,
    baseurl: []const u8,
    url: []const u8,

    fn add(self: *Checker, path: []const u8, html: ?[]const u8) !void {
        const key = if (std.mem.startsWith(u8, path, "/")) path else try std.fmt.allocPrint(self.a, "/{s}", .{path});
        try self.outputs.put(self.a, key, .{ .html = html });
    }

    /// The output a site path leads to, as a static server would serve it:
    /// "/a/" → "/a/index.html", and "/a" → "/a", "/a.html" or "/a/index.html".
    fn resolve(self: *Checker, path: []const u8) !?*Output {
        if (std.mem.endsWith(u8, path, "/")) {
            return self.outputs.getPtr(try std.fmt.allocPrint(self.a, "{s}index.html", .{path}));
        }
        if (self.outputs.getPtr(path)) |o| return o;
        if (self.outputs.getPtr(try std.fmt.allocPrint(self.a, "{s}.html", .{path}))) |o| return o;
        return self.outputs.getPtr(try std.fmt.allocPrint(self.a, "{s}/index.html", .{path}));
    }

    fn hasId(self: *Checker, out: *Output, id: []const u8) !bool {
        if (out.ids == null) {
            var ids: std.StringHashMapUnmanaged(void) = .empty;
            var it = TagIterator{ .html = out.html.? };
            while (it.next()) |tag| {
                var attrs = AttrIterator{ .s = tag.attrs };
                while (attrs.next()) |attr| {
                    const is_id = std.ascii.eqlIgnoreCase(attr.name, "id") or
                        (std.ascii.eqlIgnoreCase(tag.name, "a") and std.ascii.eqlIgnoreCase(attr.name, "name"));
                    if (is_id) try ids.put(self.a, try decodeEntities(self.a, attr.value), {});
                }
            }
            out.ids = ids;
        }
        return out.ids.?.contains(id);
    }

    /// Check one link on the page at `page_url`; null when it is fine (or
    /// not ours to check).
    fn check(self: *Checker, page_url: []const u8, page_out: *Output, raw: []const u8) !?Broken.Reason {
        var link = std.mem.trim(u8, try decodeEntities(self.a, raw), " \t\r\n");
        if (link.len == 0) return null;
        // Absolute links to the site itself are checked like local ones.
        if (self.url.len > 0 and std.mem.startsWith(u8, link, self.url)) {
            const rest = link[self.url.len..];
            if (rest.len == 0) {
                link = "/";
            } else if (rest[0] == '/' or rest[0] == '?' or rest[0] == '#') link = rest;
        }
        if (hasScheme(link) or std.mem.startsWith(u8, link, "//")) return null;

        var fragment: []const u8 = "";
        if (std.mem.indexOfScalar(u8, link, '#')) |i| {
            fragment = link[i + 1 ..];
            link = link[0..i];
        }
        if (std.mem.indexOfScalar(u8, link, '?')) |i| link = link[0..i];

        var target = page_out;
        if (link.len > 0) {
            var path = if (link[0] == '/') link else try joinRelative(self.a, page_url, link);
            path = try normalize(self.a, path);
            if (self.baseurl.len > 0) {
                if (!std.mem.startsWith(u8, path, self.baseurl)) return .missing;
                path = path[self.baseurl.len..];
                if (path.len == 0) path = "/";
                if (path[0] != '/') return .missing;
            }
            target = try self.resolve(try util.unescapePath(self.a, path)) orelse return .missing;
        }
        if (fragment.len == 0 or target.html == null) return null;
        const id = try util.unescapePath(self.a, fragment);
        // Browsers scroll to the top for these without an element.
        if (std.mem.eql(u8, id, "top")) return null;
        if (!try self.hasId(target, id)) return .fragment;
        return null;
    }
};

/// Check the links in the site's rendered output (call after `render`).
/// Returns the broken ones, in page order.
pub fn check(site: *Site) ![]const Broken {
    const a = site.arena;
    var c = Checker{
        .a = a,
        .site = site,
        .baseurl = std.mem.trimEnd(u8, site.baseurl(), "/"),
        .url = if (site.config.get("url")) |u| (if (u == .string) std.mem.trimEnd(u8, u.string, "/") else "") else "",
    };

    // Pages to check: the written HTML documents and pages.
    var pages = std.ArrayList(*site_mod.Document).empty;
    for (site.collections.items) |col| {
        if (!col.writes()) continue;
        try pages.appendSlice(a, col.docs.items);
        for (col.files.items) |f| try c.add(f.dest_path, null);
    }
    try pages.appendSlice(a, site.pages.items);
    for (site.static_files.items) |f| try c.add(f.dest_path, null);
    for (site.extra_files.items) |f| try c.add(f.path, null);
    for (pages.items) |doc| try c.add(try doc.destPath(a), if (isHtml(doc.outputExt())) doc.output orelse "" else null);

    var broken = std.ArrayList(Broken).empty;
    for (pages.items) |doc| {
        if (!isHtml(doc.outputExt())) continue;
        const html = doc.output orelse continue;
        const page_out = c.outputs.getPtr(try ensureSlash(a, try doc.destPath(a))).?;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var it = TagIterator{ .html = html };
        while (it.next()) |tag| {
            var attrs = AttrIterator{ .s = tag.attrs };
            while (attrs.next()) |attr| {
                if (!std.ascii.eqlIgnoreCase(attr.name, "href") and !std.ascii.eqlIgnoreCase(attr.name, "src")) continue;
                // <link rel="canonical"> and the like on generated pages
                // point at the site's URL, which is checked like any other.
                if (seen.contains(attr.value)) continue;
                try seen.put(a, attr.value, {});
                if (try c.check(doc.url, page_out, attr.value)) |reason| {
                    try broken.append(a, .{ .page = doc.relative_path, .link = attr.value, .reason = reason });
                }
            }
        }
    }
    return broken.items;
}

/// Print the broken links as warnings. Returns how many there are.
pub fn report(site: *Site, broken: []const Broken) usize {
    for (broken) |b| switch (b.reason) {
        .missing => site.warn("{s}: broken link: {s}", .{ b.page, b.link }),
        .fragment => site.warn("{s}: link to a missing anchor: {s}", .{ b.page, b.link }),
    };
    return broken.len;
}

fn ensureSlash(a: Allocator, path: []const u8) ![]const u8 {
    return if (std.mem.startsWith(u8, path, "/")) path else std.fmt.allocPrint(a, "/{s}", .{path});
}

fn isHtml(ext: []const u8) bool {
    return std.mem.eql(u8, ext, ".html") or std.mem.eql(u8, ext, ".htm") or std.mem.eql(u8, ext, ".xhtml");
}

/// Whether a link starts with a URL scheme ("https:", "mailto:", ...).
pub fn hasScheme(link: []const u8) bool {
    for (link, 0..) |ch, i| {
        if (ch == ':') return i > 0;
        if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
        if (i == 0 and !std.ascii.isAlphabetic(ch)) return false;
    }
    return false;
}

/// `link` relative to the page at `page_url`.
pub fn joinRelative(a: Allocator, page_url: []const u8, link: []const u8) ![]const u8 {
    const dir = if (std.mem.lastIndexOfScalar(u8, page_url, '/')) |i| page_url[0 .. i + 1] else "/";
    return std.fmt.allocPrint(a, "{s}{s}", .{ dir, link });
}

/// Resolve "." and ".." segments, keeping a trailing slash.
pub fn normalize(a: Allocator, path: []const u8) ![]const u8 {
    var parts = std.ArrayList([]const u8).empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            _ = parts.pop();
        } else try parts.append(a, p);
    }
    var out = std.ArrayList(u8).empty;
    for (parts.items) |p| {
        try out.append(a, '/');
        try out.appendSlice(a, p);
    }
    const trailing = std.mem.endsWith(u8, path, "/") or std.mem.endsWith(u8, path, "/.") or std.mem.endsWith(u8, path, "/..");
    if (out.items.len == 0 or trailing) try out.append(a, '/');
    return out.items;
}

/// Decode the character references attribute values use (&amp;, &#39;, ...).
pub fn decodeEntities(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |end| if (end - i <= 10) {
            const name = s[i + 1 .. end];
            const named = [_]struct { []const u8, []const u8 }{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } };
            var decoded: ?[]const u8 = null;
            for (named) |n| if (std.mem.eql(u8, name, n[0])) {
                decoded = n[1];
            };
            if (decoded) |d| {
                try out.appendSlice(a, d);
                i = end + 1;
                continue;
            }
            if (name.len > 1 and name[0] == '#') {
                const code = if (name[1] == 'x' or name[1] == 'X')
                    std.fmt.parseInt(u21, name[2..], 16) catch null
                else
                    std.fmt.parseInt(u21, name[1..], 10) catch null;
                if (code) |cp| {
                    var buf: [4]u8 = undefined;
                    if (std.unicode.utf8Encode(cp, &buf)) |n| {
                        try out.appendSlice(a, buf[0..n]);
                        i = end + 1;
                        continue;
                    } else |_| {}
                }
            }
        };
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

/// The start tags of an HTML document, skipping comments and the contents
/// of <script>, <style> and <textarea>.
pub const TagIterator = struct {
    html: []const u8,
    pos: usize = 0,

    pub const Tag = struct { name: []const u8, attrs: []const u8 };

    pub fn next(self: *TagIterator) ?Tag {
        const h = self.html;
        while (std.mem.indexOfScalarPos(u8, h, self.pos, '<')) |lt| {
            self.pos = lt + 1;
            if (std.mem.startsWith(u8, h[lt..], "<!--")) {
                self.pos = if (std.mem.indexOfPos(u8, h, lt + 4, "-->")) |e| e + 3 else h.len;
                continue;
            }
            if (lt + 1 >= h.len or !std.ascii.isAlphabetic(h[lt + 1])) continue;
            var i = lt + 1;
            while (i < h.len and (std.ascii.isAlphanumeric(h[i]) or h[i] == '-')) i += 1;
            const name = h[lt + 1 .. i];
            // The end of the tag, past quoted attribute values.
            var j = i;
            var quote: u8 = 0;
            while (j < h.len) : (j += 1) {
                const ch = h[j];
                if (quote != 0) {
                    if (ch == quote) quote = 0;
                } else if (ch == '"' or ch == '\'') {
                    quote = ch;
                } else if (ch == '>') break;
            }
            const attrs = h[i..@min(j, h.len)];
            self.pos = @min(j + 1, h.len);
            for ([_][]const u8{ "</script", "</style", "</textarea" }) |close| if (std.ascii.eqlIgnoreCase(name, close[2..])) {
                self.pos = if (indexOfIgnoreCase(h, self.pos, close)) |e| e else h.len;
            };
            return .{ .name = name, .attrs = attrs };
        }
        self.pos = h.len;
        return null;
    }
};

fn indexOfIgnoreCase(h: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len > h.len) return null;
    var i = start;
    while (i + needle.len <= h.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(h[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// The attributes in a start tag's text (after its name).
pub const AttrIterator = struct {
    s: []const u8,
    pos: usize = 0,

    pub const Attr = struct { name: []const u8, value: []const u8 };

    pub fn next(self: *AttrIterator) ?Attr {
        const s = self.s;
        while (true) {
            while (self.pos < s.len and (std.ascii.isWhitespace(s[self.pos]) or s[self.pos] == '/')) self.pos += 1;
            if (self.pos >= s.len) return null;
            const start = self.pos;
            while (self.pos < s.len and !std.ascii.isWhitespace(s[self.pos]) and s[self.pos] != '=' and s[self.pos] != '/') self.pos += 1;
            const name = s[start..self.pos];
            while (self.pos < s.len and std.ascii.isWhitespace(s[self.pos])) self.pos += 1;
            if (self.pos >= s.len or s[self.pos] != '=') {
                if (name.len == 0) self.pos += 1;
                return .{ .name = name, .value = "" };
            }
            self.pos += 1;
            while (self.pos < s.len and std.ascii.isWhitespace(s[self.pos])) self.pos += 1;
            if (self.pos < s.len and (s[self.pos] == '"' or s[self.pos] == '\'')) {
                const q = s[self.pos];
                const vstart = self.pos + 1;
                const vend = std.mem.indexOfScalarPos(u8, s, vstart, q) orelse s.len;
                self.pos = @min(vend + 1, s.len);
                return .{ .name = name, .value = s[vstart..vend] };
            }
            const vstart = self.pos;
            while (self.pos < s.len and !std.ascii.isWhitespace(s[self.pos])) self.pos += 1;
            return .{ .name = name, .value = s[vstart..self.pos] };
        }
    }
};

test normalize {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    try std.testing.expectEqualStrings("/a/c", try normalize(aa, "/a/b/../c"));
    try std.testing.expectEqualStrings("/a/", try normalize(aa, "/a/./"));
    try std.testing.expectEqualStrings("/", try normalize(aa, "/a/.."));
    try std.testing.expectEqualStrings("/a/b/x.png", try joinRelative(aa, "/a/b/", "x.png"));
    try std.testing.expectEqualStrings("/a/x.png", try joinRelative(aa, "/a/b.html", "x.png"));
}

test hasScheme {
    try std.testing.expect(hasScheme("https://x"));
    try std.testing.expect(hasScheme("mailto:a@b"));
    try std.testing.expect(!hasScheme("/a:b"));
    try std.testing.expect(!hasScheme("a/b:c"));
    try std.testing.expect(!hasScheme(":x"));
}

test TagIterator {
    var it = TagIterator{ .html = "<p>x</p><!-- <a href=\"no\"> --><script>if (a<b) '<a href=x>'</script><a class='c' href=\"/y\">" };
    try std.testing.expectEqualStrings("p", it.next().?.name);
    try std.testing.expectEqualStrings("script", it.next().?.name);
    const a = it.next().?;
    try std.testing.expectEqualStrings("a", a.name);
    var attrs = AttrIterator{ .s = a.attrs };
    try std.testing.expectEqualStrings("c", attrs.next().?.value);
    const href = attrs.next().?;
    try std.testing.expectEqualStrings("href", href.name);
    try std.testing.expectEqualStrings("/y", href.value);
    try std.testing.expect(it.next() == null);
}

test decodeEntities {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a&b'c\u{e9}", try decodeEntities(arena.allocator(), "a&amp;b&#39;c&#xE9;"));
}
