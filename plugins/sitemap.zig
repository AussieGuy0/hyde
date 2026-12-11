//! /sitemap.xml listing the site's pages, documents and HTML/PDF files, and
//! /robots.txt pointing to it (as jekyll-sitemap writes them). A site's own
//! sitemap.xml or robots.txt is left alone, and `sitemap: false` in front
//! matter leaves a page out.
const std = @import("std");
const hyde = @import("hyde");
const liquid = hyde.liquid;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Site = hyde.Site;
const Document = hyde.Document;

pub const plugin = hyde.Plugin{
    .names = &.{ "sitemap", "jekyll-sitemap" },
    .generate = generate,
};

fn sourceExists(site: *Site, rel: []const u8) bool {
    const path = std.fs.path.join(site.arena, &.{ site.source, rel }) catch return false;
    std.Io.Dir.cwd().access(site.io, path, .{}) catch return false;
    return true;
}

fn listed(doc: *const Document) bool {
    if (doc.data.get("sitemap")) |v| if (v == .bool and !v.bool) return false;
    return true;
}

/// jekyll-sitemap's `html_pages`: pages with an HTML extension or a URL
/// ending in "/".
fn isHtmlPage(doc: *const Document) bool {
    for ([_][]const u8{ ".html", ".xhtml", ".htm" }) |ext| if (std.mem.eql(u8, doc.ext, ext)) return true;
    return std.mem.endsWith(u8, doc.url, "/");
}

fn isListedFile(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".htm", ".html", ".xhtml", ".pdf" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

fn xmlschema(a: Allocator, t: hyde.util.Time) ![]const u8 {
    return liquid.date.strftime(a, t, "%Y-%m-%dT%H:%M:%S%:z");
}

fn lastModified(site: *Site, doc: *const Document, use_date: bool) !?[]const u8 {
    if (doc.data.get("last_modified_at")) |v| if (v != .nil) {
        const s = try v.toString(site.arena);
        if (hyde.util.parseTime(s, site.time.epoch)) |t| return try xmlschema(site.arena, t);
    };
    if (use_date) if (doc.date) |d| return try xmlschema(site.arena, d);
    return null;
}

fn writeUrl(site: *Site, out: *std.ArrayList(u8), url: []const u8, lastmod: ?[]const u8) !void {
    const a = site.arena;
    const loc = try hyde.filters.absoluteUrlOf(a, site, try std.mem.replaceOwned(u8, a, url, "/index.html", "/"));
    try out.print(a, "<url>\n<loc>{s}</loc>\n", .{try hyde.filters.xmlEscapeString(a, loc)});
    if (lastmod) |m| try out.print(a, "<lastmod>{s}</lastmod>\n", .{m});
    try out.appendSlice(a, "</url>\n");
}

fn addPage(site: *Site, name: []const u8, content: []const u8) !void {
    const a = site.arena;
    var data = Value.Object.init(a);
    try data.put("layout", .nil);
    try data.put("sitemap", .{ .bool = false });
    try data.put("render_with_liquid", .{ .bool = false });
    try site.pages.append(a, try site.newPage("", name, data, content));
}

fn generate(site: *Site) !void {
    const a = site.arena;
    if (!sourceExists(site, "sitemap.xml")) {
        var out = std.ArrayList(u8).empty;
        try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
        if (sourceExists(site, "sitemap.xsl")) {
            const xsl = try hyde.filters.absoluteUrlOf(a, site, "/sitemap.xsl");
            try out.print(a, "<?xml-stylesheet type=\"text/xsl\" href=\"{s}\"?>\n", .{try hyde.filters.xmlEscapeString(a, xsl)});
        }
        try out.appendSlice(a, "<urlset xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:schemaLocation=\"http://www.sitemaps.org/schemas/sitemap/0.9 http://www.sitemaps.org/schemas/sitemap/0.9/sitemap.xsd\" xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n");
        for (site.collections.items) |c| {
            if (!c.writes()) continue;
            for (c.docs.items) |doc| if (listed(doc)) try writeUrl(site, &out, doc.url, try lastModified(site, doc, true));
        }
        for (site.pages.items) |doc| {
            if (!isHtmlPage(doc) or !listed(doc) or std.mem.eql(u8, doc.url, "/404.html")) continue;
            try writeUrl(site, &out, doc.url, try lastModified(site, doc, false));
        }
        for (site.static_files.items) |f| {
            if (!isListedFile(f.relative_path) or std.mem.eql(u8, std.fs.path.basename(f.relative_path), "404.html")) continue;
            const path = try std.fs.path.join(a, &.{ site.source, f.relative_path });
            const stat = std.Io.Dir.cwd().statFile(site.io, path, .{}) catch continue;
            const mtime: hyde.util.Time = .{ .epoch = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_s)) };
            try writeUrl(site, &out, f.dest_path, try xmlschema(a, mtime));
        }
        try out.appendSlice(a, "</urlset>\n");
        try addPage(site, "sitemap.xml", out.items);
    }
    if (!sourceExists(site, "robots.txt")) {
        const url = try hyde.filters.absoluteUrlOf(a, site, "/sitemap.xml");
        try addPage(site, "robots.txt", try std.fmt.allocPrint(a, "Sitemap: {s}\n", .{url}));
    }
}

test isHtmlPage {
    var site: Site = undefined;
    var doc: Document = .{ .site = &site, .kind = .page, .relative_path = "a.md", .name = "a.md", .basename = "a", .ext = ".md", .data = undefined, .content = "", .url = "/a/" };
    try std.testing.expect(isHtmlPage(&doc));
    doc.url = "/a.html";
    try std.testing.expect(!isHtmlPage(&doc));
    doc.ext = ".html";
    try std.testing.expect(isHtmlPage(&doc));
}
