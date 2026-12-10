//! Redirect pages for `redirect_from:` and `redirect_to:` in front matter,
//! and /redirects.json listing them (as jekyll-redirect-from does).
const std = @import("std");
const hyde = @import("hyde");
const liquid = hyde.liquid;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Site = hyde.Site;
const Document = hyde.Document;

pub const plugin = hyde.Plugin{
    .names = &.{ "redirect_from", "jekyll-redirect-from" },
    .generate = generate,
};

const layout_source = @embedFile("redirect.html");

fn stringList(a: Allocator, v: ?Value) ![]const []const u8 {
    const val = v orelse return &.{};
    var out = std.ArrayList([]const u8).empty;
    switch (val) {
        .nil => {},
        .array => |arr| for (arr) |x| if (x != .nil) try out.append(a, try x.toString(a)),
        else => try out.append(a, try val.toString(a)),
    }
    return out.items;
}

fn target(site: *Site, to: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, to, "http://") or std.mem.startsWith(u8, to, "https://")) return to;
    return hyde.filters.absoluteUrlOf(site.arena, site, to);
}

fn redirectPage(site: *Site, from_in: []const u8, to: []const u8) !*Document {
    const a = site.arena;
    const from = if (std.mem.startsWith(u8, from_in, "/")) from_in else try std.fmt.allocPrint(a, "/{s}", .{from_in});
    var redirect = Value.Object.init(a);
    try redirect.put("from", .{ .string = from });
    try redirect.put("to", .{ .string = try target(site, to) });
    var data = Value.Object.init(a);
    try data.put("sitemap", .{ .bool = false });
    try data.put("layout", .{ .string = "redirect" });
    try data.put("permalink", .{ .string = from });
    try data.put("redirect", .{ .object = redirect });
    return site.newPage("", "redirect.html", data, "");
}

fn generate(site: *Site) !void {
    const a = site.arena;
    try site.addLayout("redirect", Value.Object.init(a), layout_source);
    var docs = std.ArrayList(*Document).empty;
    for (site.collections.items) |c| if (c.writes()) try docs.appendSlice(a, c.docs.items);
    try docs.appendSlice(a, site.pages.items);
    var redirects = std.ArrayList(struct { []const u8, []const u8 }).empty;
    for (docs.items) |doc| {
        for (try stringList(a, doc.data.get("redirect_from"))) |from| {
            const page = try redirectPage(site, from, doc.url);
            try site.pages.append(a, page);
            const r = page.data.get("redirect").?.object;
            try redirects.append(a, .{ r.get("from").?.string, r.get("to").?.string });
        }
        const to_list = try stringList(a, doc.data.get("redirect_to"));
        if (to_list.len > 0) {
            const page = try redirectPage(site, doc.url, to_list[0]);
            var it = page.data.iterator();
            while (it.next()) |e| try doc.data.put(e.key_ptr.*, e.value_ptr.*);
            doc.content = "";
            const r = page.data.get("redirect").?.object;
            try redirects.append(a, .{ r.get("from").?.string, r.get("to").?.string });
        }
    }
    // redirects.json, unless disabled or the site has its own.
    if (site.config.get("redirect_from")) |cfg| if (cfg == .object) if (cfg.object.get("json")) |j| if (j == .bool and !j.bool) return;
    const json_path = try std.fs.path.join(a, &.{ site.source, "redirects.json" });
    if (std.Io.Dir.cwd().access(site.io, json_path, .{})) |_| return else |_| {}
    var json = std.ArrayList(u8).empty;
    try json.append(a, '{');
    for (redirects.items, 0..) |r, i| {
        if (i > 0) try json.append(a, ',');
        try hyde.filters.writeJsonString(a, &json, r[0]);
        try json.append(a, ':');
        try hyde.filters.writeJsonString(a, &json, r[1]);
    }
    try json.append(a, '}');
    var data = Value.Object.init(a);
    try data.put("layout", .nil);
    try site.pages.append(a, try site.newPage("", "redirects.json", data, json.items));
}
