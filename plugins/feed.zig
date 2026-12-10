//! An Atom feed of the site's posts at /feed.xml (as jekyll-feed writes
//! it), and `{% feed_meta %}` for the `<link>` pointing to it.
//!
//! Settings under `feed:` in `_config.yml`: `path`, `posts_limit`,
//! `excerpt_only`, `categories` and `collections`, as in jekyll-feed.
const std = @import("std");
const hyde = @import("hyde");
const liquid = hyde.liquid;
const util = hyde.util;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Site = hyde.Site;

pub const plugin = hyde.Plugin{
    .names = &.{ "feed", "jekyll-feed" },
    .setup = setup,
    .generate = generate,
};

const template_source = @embedFile("feed.xml");

fn setup(site: *Site) !void {
    try site.registerTag("feed_meta", .{ .data = site, .render = feedMeta });
}

fn config(site: *Site) ?Value.Object {
    const v = site.config.get("feed") orelse return null;
    return if (v == .object) v.object else null;
}

fn configGet(site: *Site, key: []const u8) ?Value {
    const c = config(site) orelse return null;
    const v = c.get(key) orelse return null;
    return if (v == .nil) null else v;
}

/// jekyll-feed's MINIFY_REGEX: whitespace after `>` or `}` removed.
fn minify(a: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        try out.append(a, s[i]);
        if (s[i] == '>' or s[i] == '}') {
            while (i + 1 < s.len and std.ascii.isWhitespace(s[i + 1])) i += 1;
        }
    }
    return out.items;
}

fn sourceExists(site: *Site, rel: []const u8) bool {
    const path = std.fs.path.join(site.arena, &.{ site.source, rel }) catch return false;
    std.Io.Dir.cwd().access(site.io, path, .{}) catch return false;
    return true;
}

fn feedPath(site: *Site, collection: []const u8, category: ?[]const u8) ![]const u8 {
    const a = site.arena;
    const is_posts = std.mem.eql(u8, collection, "posts");
    const prefix = if (is_posts) "/feed" else try std.fmt.allocPrint(a, "/feed/{s}", .{collection});
    if (category) |c| return std.fmt.allocPrint(a, "{s}/{s}.xml", .{ prefix, c });
    if (collectionMeta(site, collection)) |meta| if (meta.get("path")) |p| if (p == .string) return p.string;
    if (is_posts) if (configGet(site, "path")) |p| if (p == .string) return p.string;
    return std.fmt.allocPrint(a, "{s}.xml", .{prefix});
}

fn collectionMeta(site: *Site, name: []const u8) ?Value.Object {
    const colls = configGet(site, "collections") orelse return null;
    if (colls != .object) return null;
    const m = colls.object.get(name) orelse return null;
    return if (m == .object) m.object else null;
}

fn generate(site: *Site) !void {
    const a = site.arena;
    const content = try minify(a, template_source);
    // Feeds per collection: posts, plus those listed under feed.collections.
    var names = std.ArrayList([]const u8).empty;
    try names.append(a, "posts");
    if (configGet(site, "collections")) |colls| switch (colls) {
        .array => |arr| for (arr) |c| if (c == .string and !std.mem.eql(u8, c.string, "posts")) try names.append(a, c.string),
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| if (!std.mem.eql(u8, e.key_ptr.*, "posts")) try names.append(a, e.key_ptr.*);
        },
        else => {},
    };
    for (names.items) |name| {
        var categories = std.ArrayList(?[]const u8).empty;
        const cats = if (collectionMeta(site, name)) |m| m.get("categories") else if (std.mem.eql(u8, name, "posts")) configGet(site, "categories") else null;
        if (cats) |cv| if (cv == .array) for (cv.array) |c| try categories.append(a, try c.toString(a));
        try categories.append(a, null);
        for (categories.items) |category| {
            const path = try feedPath(site, name, category);
            if (sourceExists(site, path)) continue;
            var data = Value.Object.init(a);
            try data.put("layout", .nil);
            try data.put("sitemap", .{ .bool = false });
            try data.put("xsl", .{ .bool = sourceExists(site, "feed.xslt.xml") });
            try data.put("collection", .{ .string = name });
            try data.put("category", if (category) |c| Value{ .string = c } else .nil);
            try data.put("tags", .nil);
            const rel = std.mem.trimStart(u8, path, "/");
            const page = try site.newPage(std.fs.path.dirname(rel) orelse "", std.fs.path.basename(rel), data, content);
            try site.pages.append(a, page);
        }
    }
}

fn feedMeta(data: ?*anyopaque, a: Allocator, ctx: *liquid.Context, markup: []const u8, body: ?[]const u8) anyerror![]const u8 {
    _ = ctx;
    _ = markup;
    _ = body;
    const site: *Site = @ptrCast(@alignCast(data.?));
    const path = try feedPath(site, "posts", null);
    const href = try hyde.filters.absoluteUrlOf(a, site, path);
    var out = std.ArrayList(u8).empty;
    try out.print(a, "<link type=\"application/atom+xml\" rel=\"alternate\" href=\"{s}\"", .{href});
    const title = site.config.get("title") orelse site.config.get("name");
    if (title) |t| if (t != .nil) try out.print(a, " title=\"{s}\"", .{try t.toString(a)});
    try out.appendSlice(a, " />");
    return out.items;
}
