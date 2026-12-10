//! `{% seo %}`: title, description, canonical URL, Open Graph, Twitter and
//! JSON-LD metadata, as jekyll-seo-tag writes them.
const std = @import("std");
const hyde = @import("hyde");
const liquid = hyde.liquid;
const util = hyde.util;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Site = hyde.Site;

pub const plugin = hyde.Plugin{
    .names = &.{ "seo", "jekyll-seo-tag" },
    .setup = setup,
};

/// The version of jekyll-seo-tag whose output this matches.
const compat_version = "2.8.0";

const template_source = @embedFile("seo.html");

var template: []const u8 = "";

fn setup(site: *Site) !void {
    template = try minify(site.arena, template_source);
    try site.registerTag("seo", .{ .data = site, .render = render });
}

/// jekyll-seo-tag's MINIFY_REGEX: `(?<=[{}]|[>,]\n)\s+(?=[{}<])` removed.
fn minify(a: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < s.len) {
        const behind = (i >= 1 and (s[i - 1] == '{' or s[i - 1] == '}')) or
            (i >= 2 and (s[i - 2] == '>' or s[i - 2] == ',') and s[i - 1] == '\n');
        if (behind and std.ascii.isWhitespace(s[i])) {
            var j = i;
            while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
            if (j < s.len and (s[j] == '{' or s[j] == '}' or s[j] == '<')) {
                i = j;
                continue;
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

fn render(data: ?*anyopaque, a: Allocator, ctx: *liquid.Context, markup: []const u8, body: ?[]const u8) anyerror![]const u8 {
    _ = body;
    const site: *Site = @ptrCast(@alignCast(data.?));
    const page = ctx.get("page") orelse Value.nil;
    const seo = try buildSeo(site, a, page, markup);
    return site.renderTemplate(template, "seo tag", &.{
        .{ .name = "page", .value = page },
        .{ .name = "seo_tag", .value = .{ .object = seo } },
    });
}

const Ctx = struct {
    site: *Site,
    a: Allocator,
    page: Value,
    site_value: Value,

    fn pageGet(self: Ctx, key: []const u8) !?Value {
        return util.present(self.a, self.page, key);
    }

    fn siteGet(self: Ctx, key: []const u8) !?Value {
        return util.present(self.a, self.site_value, key);
    }

    /// markdownify | strip_html | normalize_whitespace | escape_once; null
    /// when empty.
    fn formatString(self: Ctx, v: ?Value) !?[]const u8 {
        const s = try util.string(self.a, v) orelse return null;
        const html = try self.site.markdownify(s);
        const text = try util.stripHtml(self.a, html);
        const norm = try hyde.filters.normalizeWhitespaceString(self.a, text);
        const out = try util.escapeOnce(self.a, norm);
        return if (out.len == 0) null else out;
    }

    fn absoluteUrl(self: Ctx, s: []const u8) ![]const u8 {
        return hyde.filters.absoluteUrlOf(self.a, self.site, s);
    }

    fn xmlschema(self: Ctx, v: Value) !?[]const u8 {
        const s = try util.string(self.a, v) orelse return null;
        const t = util.parseTime(s, self.site.time.epoch) orelse return s;
        return try liquid.date.strftime(self.a, t, "%Y-%m-%dT%H:%M:%S%:z");
    }
};

fn str(s: ?[]const u8) Value {
    return if (s) |x| .{ .string = x } else .nil;
}

fn isHomepageOrAbout(url: []const u8) bool {
    // ^/(about/)?(index.html?)?$
    var rest = url;
    if (rest.len == 0 or rest[0] != '/') return false;
    rest = rest[1..];
    if (std.mem.startsWith(u8, rest, "about/")) rest = rest[6..];
    return rest.len == 0 or std.mem.eql(u8, rest, "index.htm") or std.mem.eql(u8, rest, "index.html");
}

fn buildSeo(site: *Site, a: Allocator, page: Value, markup: []const u8) !Value.Object {
    const c = Ctx{ .site = site, .a = a, .page = page, .site_value = .{ .drop = liquid.Drop.of(site) } };
    var seo = Value.Object.init(a);

    const site_title = try c.formatString(try c.siteGet("title") orelse try c.siteGet("name"));
    const site_tagline = try c.formatString(try c.siteGet("tagline"));
    const site_description = try c.formatString(try c.siteGet("description"));
    const page_title = try c.formatString(try c.pageGet("title")) orelse site_title;

    // title
    var title: ?[]const u8 = null;
    if (site_title != null and !(page_title != null and std.mem.eql(u8, page_title.?, site_title.?))) {
        title = try std.fmt.allocPrint(a, "{s} | {s}", .{ page_title.?, site_title.? });
    } else if (site_description != null and site_title != null) {
        title = try std.fmt.allocPrint(a, "{s} | {s}", .{ site_title.?, site_tagline orelse site_description.? });
    } else {
        title = page_title orelse site_title;
    }
    const show_title = title != null and !containsIgnoreCase(markup, "title=false");

    const description = try c.formatString(try c.pageGet("description") orelse try c.pageGet("excerpt")) orelse site_description;

    // author
    var author = Value.Object.init(a);
    {
        var sources: [3]?Value = .{ try c.pageGet("author"), null, try c.siteGet("author") };
        if (try c.pageGet("authors")) |list| if (list == .array and list.array.len > 0) {
            sources[1] = list.array[0];
        };
        var resolved: ?Value = null;
        for (sources) |s| if (s) |v| {
            const text = try v.toString(a);
            if (v == .object or text.len > 0) {
                resolved = v;
                break;
            }
        };
        if (resolved) |r| switch (r) {
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| try author.put(e.key_ptr.*, e.value_ptr.*);
            },
            .string => |s| {
                try author.put("name", .{ .string = s });
                if (try util.present(a, try c.siteGet("data"), "authors")) |authors| {
                    if (try util.present(a, authors, s)) |h| if (h == .object) {
                        var it = h.object.iterator();
                        while (it.next()) |e| try author.put(e.key_ptr.*, e.value_ptr.*);
                    };
                }
            },
            else => {},
        };
        const tw = author.get("twitter") orelse author.get("name");
        if (tw) |t| if (t == .string) {
            try author.put("twitter", .{ .string = if (std.mem.startsWith(u8, t.string, "@")) t.string[1..] else t.string });
        };
    }
    const author_name = if (author.get("name")) |n| try util.string(a, n) else null;

    // urls and dates
    const page_url = try util.string(a, try c.pageGet("url")) orelse "";
    const canonical = if (try util.string(a, try c.pageGet("canonical_url"))) |cu| (if (cu.len > 0) cu else null) else null;
    const canonical_url = canonical orelse blk: {
        var u = try c.absoluteUrl(page_url);
        if (std.mem.endsWith(u8, u, "/index.html")) u = try std.fmt.allocPrint(a, "{s}/", .{u[0 .. u.len - "/index.html".len]});
        break :blk u;
    };
    const page_seo = if (try c.pageGet("seo")) |v| (if (v == .object) v else null) else null;
    const homepage = isHomepageOrAbout(page_url);
    const date = try c.pageGet("date");
    const date_published = if (date) |d| try c.xmlschema(d) else null;
    const modified_src = (try util.present(a, page_seo, "date_modified")) orelse (try c.pageGet("last_modified_at")) orelse date;
    const date_modified = if (modified_src) |d| try c.xmlschema(d) else null;
    const type_ = if (try util.string(a, try util.present(a, page_seo, "type"))) |t| t else if (homepage) "WebSite" else if (date != null) "BlogPosting" else "WebPage";

    const site_social = if (try c.siteGet("social")) |v| (if (v == .object) v else null) else null;
    const links = (try util.present(a, page_seo, "links")) orelse if (homepage) try util.present(a, site_social, "links") else null;
    const name = if (try util.present(a, page_seo, "name")) |n|
        try c.formatString(n)
    else if (!homepage)
        null
    else if (try util.present(a, site_social, "name")) |n|
        try c.formatString(n)
    else
        site_title;
    const logo = if (try util.string(a, try c.siteGet("logo"))) |l|
        try hyde.filters.uriEscapeString(a, try c.absoluteUrl(l))
    else
        null;

    // image
    var image: ?Value = null;
    if (try c.pageGet("image")) |img| {
        var obj = Value.Object.init(a);
        switch (img) {
            .object => |o| {
                try obj.put("path", .nil);
                var it = o.iterator();
                while (it.next()) |e| try obj.put(e.key_ptr.*, e.value_ptr.*);
            },
            else => try obj.put("path", .{ .string = try img.toString(a) }),
        }
        const raw = obj.get("path") orelse obj.get("facebook") orelse obj.get("twitter");
        if (try util.string(a, raw)) |p| if (p.len > 0) {
            const abs = if (std.mem.indexOf(u8, p, "://") == null) try c.absoluteUrl(p) else p;
            try obj.put("path", .{ .string = try hyde.filters.uriEscapeString(a, abs) });
            image = .{ .object = obj };
        };
    }

    // JSON-LD: keys sorted, nils left out.
    var json = std.ArrayList(u8).empty;
    {
        var fields = std.ArrayList(struct { []const u8, Value }).empty;
        try fields.append(a, .{ "@context", .{ .string = "https://schema.org" } });
        try fields.append(a, .{ "@type", .{ .string = type_ } });
        if (author_name) |n| {
            const at = author.get("type");
            const valid = if (at) |t| (t == .string and (std.mem.eql(u8, t.string, "Organization") or std.mem.eql(u8, t.string, "Person"))) else true;
            if (valid) {
                var obj = Value.Object.init(a);
                try obj.put("@type", if (at) |t| t else .{ .string = "Person" });
                try obj.put("name", .{ .string = n });
                if (author.get("url")) |u| try obj.put("url", u);
                try fields.append(a, .{ "author", .{ .object = obj } });
            }
        }
        if (date_modified) |d| try fields.append(a, .{ "dateModified", .{ .string = d } });
        if (date_published) |d| try fields.append(a, .{ "datePublished", .{ .string = d } });
        if (description) |d| try fields.append(a, .{ "description", .{ .string = d } });
        if (page_title) |t| try fields.append(a, .{ "headline", .{ .string = t } });
        if (image) |img| {
            if (img.object.count() == 1) {
                try fields.append(a, .{ "image", img.object.get("path").? });
            } else {
                var obj = Value.Object.init(a);
                var it = img.object.iterator();
                while (it.next()) |e| if (!std.mem.eql(u8, e.key_ptr.*, "path")) try obj.put(e.key_ptr.*, e.value_ptr.*);
                try obj.put("url", img.object.get("path").?);
                try obj.put("@type", .{ .string = "imageObject" });
                try fields.append(a, .{ "image", .{ .object = obj } });
            }
        }
        if (std.mem.eql(u8, type_, "BlogPosting") or std.mem.eql(u8, type_, "CreativeWork")) {
            var obj = Value.Object.init(a);
            try obj.put("@type", .{ .string = "WebPage" });
            try obj.put("@id", .{ .string = canonical_url });
            try fields.append(a, .{ "mainEntityOfPage", .{ .object = obj } });
        }
        if (name) |n| try fields.append(a, .{ "name", .{ .string = n } });
        if (logo) |l| {
            var lobj = Value.Object.init(a);
            try lobj.put("@type", .{ .string = "ImageObject" });
            try lobj.put("url", .{ .string = l });
            var obj = Value.Object.init(a);
            try obj.put("@type", .{ .string = "Organization" });
            try obj.put("logo", .{ .object = lobj });
            if (author_name) |n| try obj.put("name", .{ .string = n });
            try fields.append(a, .{ "publisher", .{ .object = obj } });
        }
        if (links) |l| try fields.append(a, .{ "sameAs", l });
        try fields.append(a, .{ "url", .{ .string = canonical_url } });
        try json.append(a, '{');
        for (fields.items, 0..) |f, i| {
            if (i > 0) try json.append(a, ',');
            try hyde.filters.writeJsonString(a, &json, f[0]);
            try json.append(a, ':');
            try hyde.filters.writeJson(a, &json, f[1]);
        }
        try json.append(a, '}');
    }

    try seo.put("version", .{ .string = compat_version });
    try seo.put("show_title", .{ .bool = show_title });
    try seo.put("title", str(title));
    try seo.put("page_title", str(page_title));
    try seo.put("site_title", str(site_title));
    try seo.put("description", str(description));
    try seo.put("author", .{ .object = author });
    try seo.put("canonical_url", .{ .string = canonical_url });
    const lang = try util.string(a, try c.pageGet("lang")) orelse try util.string(a, try c.siteGet("lang")) orelse "en_US";
    const locale = try util.string(a, try c.pageGet("locale")) orelse try util.string(a, try c.siteGet("locale")) orelse lang;
    try seo.put("page_locale", .{ .string = try std.mem.replaceOwned(u8, a, locale, "-", "_") });
    try seo.put("image", image orelse .nil);
    try seo.put("json_ld", .{ .string = json.items });
    return seo;
}

test "minify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("{% if x %}<a>\n<b>", try minify(arena.allocator(), "{% if x %}\n  <a>\n  <b>"));
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}
