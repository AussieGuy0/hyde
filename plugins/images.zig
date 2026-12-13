//! Images: gives each `<img>` of a local image its `width` and `height`, so
//! the browser keeps room for it while it loads, and `loading="lazy"`
//! (with `decoding="async"`) so images below the fold load as they are
//! scrolled to. It also warns about images that are too large, have no
//! alt text, or are loaded over plain http (once per image, on the first
//! page using it). An image that is only decoration can say so with
//! `role="presentation"` or `aria-hidden="true"` instead of alt text.
//!
//! The first image of a page that isn't an icon (larger than 64px) stays
//! eager, as it is likely above the fold. Attributes already on a tag are
//! kept: an image with a `width` or `height` gets neither, and one with
//! `loading` is left to load as it says (`loading="eager"` keeps one from
//! being lazy). The sizes are pixels, so a stylesheet that scales images
//! down (`max-width: 100%`) needs `height: auto` too.
//!
//! Configured under `images:` in `_config.yml`, all optional:
//!
//!     images:
//!       dimensions: true   # add width and height
//!       lazy: true         # add loading="lazy"
//!       max_size: 300kb    # warn about larger files (false: never)
//!       alt: true          # warn about images without alt text
const std = @import("std");
const hyde = @import("hyde");
pub const size = @import("images/size.zig");
const liquid = hyde.liquid;
const links = hyde.links;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Site = hyde.Site;
const Document = hyde.Document;

pub const plugin = hyde.Plugin{
    .names = &.{"images"},
    .setup = setup,
    .post_render = postRender,
};

const state_key = "images";

/// Images at most this wide and high are icons: never lazy, and they don't
/// count as a page's first image.
const icon_size = 64;

const Config = struct {
    dimensions: bool = true,
    lazy: bool = true,
    /// Bytes; 0 for no limit.
    max_size: u64 = 300_000,
    alt: bool = true,
};

const Info = struct {
    hash: u64,
    bytes: u64,
    size: ?size.Size,
};

const State = struct {
    config: Config,
    /// What each local image is, by URL path (null: no such file).
    infos: std.StringHashMapUnmanaged(?Info) = .empty,
    /// The warnings given, so an image in a layout is warned about once.
    warned: std.StringHashMapUnmanaged(void) = .empty,

    /// Whether this is the first time `kind` is warned about for `src`.
    fn firstWarning(self: *State, a: Allocator, kind: []const u8, src: []const u8) !bool {
        const key = try std.mem.concat(a, u8, &.{ kind, "\x00", src });
        const gop = try self.warned.getOrPut(a, key);
        return !gop.found_existing;
    }
};

fn setup(site: *Site) !void {
    const st = try site.arena.create(State);
    st.* = .{ .config = try parseConfig(site) };
    try site.plugin_state.put(site.arena, state_key, st);
}

fn parseConfig(site: *Site) !Config {
    var c: Config = .{};
    const v = site.config.get("images") orelse return c;
    if (v != .object) return c;
    inline for (.{ "dimensions", "lazy", "alt" }) |key| {
        if (v.object.get(key)) |b| switch (b) {
            .bool => |x| @field(c, key) = x,
            .nil => {},
            else => return site.fail("images.{s} must be true or false", .{key}),
        };
    }
    if (v.object.get("max_size")) |m| switch (m) {
        .nil => {},
        .bool => |x| {
            if (!x) c.max_size = 0;
        },
        .integer => |n| c.max_size = @intCast(@max(n, 0)),
        else => {
            const s = try m.toString(site.arena);
            c.max_size = parseSize(s) orelse return site.fail("images.max_size: '{s}' is not a size like 300kb or 1mb", .{s});
        },
    };
    return c;
}

/// "300kb", "1.5 MB", "2000" → bytes (decimal units).
fn parseSize(s: []const u8) ?u64 {
    const t = std.mem.trim(u8, s, " \t");
    var end: usize = 0;
    while (end < t.len and (std.ascii.isDigit(t[end]) or t[end] == '.')) end += 1;
    const n = std.fmt.parseFloat(f64, t[0..end]) catch return null;
    const unit = std.mem.trim(u8, t[end..], " \t");
    const units = [_]struct { []const u8, f64 }{ .{ "", 1 }, .{ "b", 1 }, .{ "kb", 1e3 }, .{ "k", 1e3 }, .{ "mb", 1e6 }, .{ "m", 1e6 } };
    for (units) |u| if (std.ascii.eqlIgnoreCase(unit, u[0])) return @intFromFloat(n * u[1]);
    return null;
}

fn formatSize(a: Allocator, bytes: u64) ![]const u8 {
    if (bytes >= 1_000_000) return std.fmt.allocPrint(a, "{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / 1e6});
    if (bytes >= 1000) return std.fmt.allocPrint(a, "{d} KB", .{(bytes + 500) / 1000});
    return std.fmt.allocPrint(a, "{d} bytes", .{bytes});
}

fn isHtml(ext: []const u8) bool {
    return std.mem.eql(u8, ext, ".html") or std.mem.eql(u8, ext, ".htm") or std.mem.eql(u8, ext, ".xhtml");
}

/// The URL path under the site of a link on the page at `page_url`, or null
/// when it leads elsewhere.
fn localPath(a: Allocator, site: *Site, page_url: []const u8, raw: []const u8) !?[]const u8 {
    var link = std.mem.trim(u8, try links.decodeEntities(a, raw), " \t\r\n");
    const url = if (site.config.get("url")) |u| (if (u == .string) std.mem.trimEnd(u8, u.string, "/") else "") else "";
    if (url.len > 0 and std.mem.startsWith(u8, link, url) and link.len > url.len and link[url.len] == '/') link = link[url.len..];
    if (link.len == 0 or links.hasScheme(link) or std.mem.startsWith(u8, link, "//")) return null;
    if (std.mem.indexOfAny(u8, link, "?#")) |i| link = link[0..i];
    var path = if (link[0] == '/') link else try links.joinRelative(a, page_url, link);
    path = try links.normalize(a, path);
    const baseurl = std.mem.trimEnd(u8, site.baseurl(), "/");
    if (baseurl.len > 0) {
        if (!std.mem.startsWith(u8, path, baseurl)) return null;
        path = path[baseurl.len..];
        if (path.len == 0 or path[0] != '/') return null;
    }
    return try hyde.util.unescapePath(a, path);
}

fn info(site: *Site, st: *State, path: []const u8, page: []const u8) !?Info {
    if (st.infos.get(path)) |i| return i;
    const gpa = std.heap.page_allocator;
    const result: ?Info = if (try site.assetBytes(gpa, path)) |bytes| blk: {
        defer gpa.free(bytes);
        const i: Info = .{ .hash = (try site.assetHash(path)).?, .bytes = bytes.len, .size = size.of(bytes) };
        if (st.config.max_size > 0 and i.bytes > st.config.max_size) {
            const a = site.arena;
            const dims = if (i.size) |s| try std.fmt.allocPrint(a, ", {d}x{d}", .{ s.width, s.height }) else "";
            site.warn("{s}: image {s} is {s}{s}, over images.max_size ({s})", .{ page, path, try formatSize(a, i.bytes), dims, try formatSize(a, st.config.max_size) });
        }
        break :blk i;
    } else null;
    try st.infos.put(site.arena, try site.arena.dupe(u8, path), result);
    return result;
}

fn postRender(site: *Site, doc: *Document) !void {
    if (doc.kind == .excerpt or !isHtml(doc.outputExt())) return;
    const html = doc.output orelse return;
    const st: *State = @ptrCast(@alignCast(site.plugin_state.get(state_key).?));
    if (try rewrite(site, st, doc.relative_path, doc.url, html)) |out| doc.output = out;
}

/// The page's HTML with the attributes added, or null when nothing changed.
fn rewrite(site: *Site, st: *State, page: []const u8, page_url: []const u8, html: []const u8) !?[]const u8 {
    const a = site.arena;
    const cfg = st.config;
    var out = std.ArrayList(u8).empty;
    var copied: usize = 0;
    var eager_left = true;
    var it = links.TagIterator{ .html = html };
    while (it.next()) |tag| {
        if (!std.ascii.eqlIgnoreCase(tag.name, "img")) continue;
        var src: ?[]const u8 = null;
        var has_size = false;
        var loading: ?[]const u8 = null;
        var has_decoding = false;
        var alt: ?[]const u8 = null;
        var decorative = false;
        var attrs = links.AttrIterator{ .s = tag.attrs };
        while (attrs.next()) |at| {
            const n = at.name;
            if (std.ascii.eqlIgnoreCase(n, "src")) {
                src = at.value;
            } else if (std.ascii.eqlIgnoreCase(n, "width") or std.ascii.eqlIgnoreCase(n, "height")) {
                has_size = true;
            } else if (std.ascii.eqlIgnoreCase(n, "loading")) {
                loading = at.value;
            } else if (std.ascii.eqlIgnoreCase(n, "decoding")) {
                has_decoding = true;
            } else if (std.ascii.eqlIgnoreCase(n, "alt")) {
                alt = at.value;
            } else if (std.ascii.eqlIgnoreCase(n, "role")) {
                if (std.ascii.eqlIgnoreCase(at.value, "presentation") or std.ascii.eqlIgnoreCase(at.value, "none")) decorative = true;
            } else if (std.ascii.eqlIgnoreCase(n, "aria-hidden")) {
                if (std.ascii.eqlIgnoreCase(at.value, "true")) decorative = true;
            }
        }
        const s = src orelse continue;
        if (cfg.alt and !decorative and std.mem.trim(u8, alt orelse "", " \t\r\n").len == 0) {
            if (try st.firstWarning(a, "alt", s)) site.warn("{s}: image without alt text: {s}", .{ page, s });
        }
        if (std.ascii.startsWithIgnoreCase(s, "http://")) {
            if (try st.firstWarning(a, "http", s)) site.warn("{s}: image loaded over http: {s}", .{ page, s });
        }

        var dims: ?size.Size = null;
        if (try localPath(a, site, page_url, s)) |path| if (try info(site, st, path, page)) |i| {
            if (site.tracking) |d| try d.addAsset(a, path, i.hash);
            dims = i.size;
        };
        const icon = if (dims) |d| d.width <= icon_size and d.height <= icon_size else false;

        var add = std.ArrayList(u8).empty;
        if (cfg.dimensions and !has_size) if (dims) |d| {
            try add.print(a, " width=\"{d}\" height=\"{d}\"", .{ d.width, d.height });
        };
        if (!icon) {
            if (loading != null) {
                eager_left = false;
            } else if (eager_left) {
                eager_left = false;
            } else if (cfg.lazy) {
                try add.appendSlice(a, " loading=\"lazy\"");
                if (!has_decoding) try add.appendSlice(a, " decoding=\"async\"");
            }
        }
        if (add.items.len == 0) continue;
        const at = @intFromPtr(tag.attrs.ptr) - @intFromPtr(html.ptr) + insertAt(tag.attrs);
        try out.appendSlice(a, html[copied..at]);
        try out.appendSlice(a, add.items);
        copied = at;
    }
    if (copied == 0) return null;
    try out.appendSlice(a, html[copied..]);
    return out.items;
}

/// Where new attributes go in a start tag's attribute text: after the last
/// attribute, before any whitespace and self-closing "/".
fn insertAt(attrs: []const u8) usize {
    var end = attrs.len;
    while (end > 0 and std.ascii.isWhitespace(attrs[end - 1])) end -= 1;
    if (end > 0 and attrs[end - 1] == '/' and (end == 1 or std.ascii.isWhitespace(attrs[end - 2]) or attrs[end - 2] == '"' or attrs[end - 2] == '\'')) {
        end -= 1;
        while (end > 0 and std.ascii.isWhitespace(attrs[end - 1])) end -= 1;
    }
    return end;
}

const testing = std.testing;

test {
    _ = size;
}

test parseSize {
    try testing.expectEqual(@as(?u64, 300_000), parseSize("300kb"));
    try testing.expectEqual(@as(?u64, 1_500_000), parseSize("1.5 MB"));
    try testing.expectEqual(@as(?u64, 2000), parseSize("2000"));
    try testing.expectEqual(@as(?u64, null), parseSize("big"));
}

test insertAt {
    try testing.expectEqual(@as(usize, 8), insertAt(" src=\"a\""));
    try testing.expectEqual(@as(usize, 8), insertAt(" src=\"a\" /"));
    try testing.expectEqual(@as(usize, 8), insertAt(" src=/a/"));
}

test "adds sizes and lazy loading to a page's images" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const src = try std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer testing.allocator.free(src);
    const header = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    try tmp.dir.createDirPath(io, "media");
    try tmp.dir.writeFile(io, .{ .sub_path = "media/a.png", .data = header ++ "\x00\x00\x06\x40\x00\x00\x03\x84\x08\x06\x00\x00\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "media/i.png", .data = header ++ "\x00\x00\x00\x10\x00\x00\x00\x10\x08\x06\x00\x00\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "_config.yml", .data = "plugins: [images]\nimages:\n  alt: false\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "---\n---\n" ++
        "<img src=\"/media/i.png\"><img src=\"media/a.png\" alt=\"A\">" ++
        "<img src=\"/media/a.png\" alt=\"B\" />" ++
        "<img src=\"/media/a.png\" width=\"5\" loading=\"eager\">" ++
        "<img src=\"https://example.com/b.png\"><img src=\"/media/missing.png\">" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const site = try Site.init(arena.allocator(), io, &.{plugin}, .{ .source = src, .time = 0 });
    try site.read();
    try site.render();
    try testing.expectEqualStrings(
        "<img src=\"/media/i.png\" width=\"16\" height=\"16\"><img src=\"media/a.png\" alt=\"A\" width=\"1600\" height=\"900\">" ++
            "<img src=\"/media/a.png\" alt=\"B\" width=\"1600\" height=\"900\" loading=\"lazy\" decoding=\"async\" />" ++
            "<img src=\"/media/a.png\" width=\"5\" loading=\"eager\">" ++
            "<img src=\"https://example.com/b.png\" loading=\"lazy\" decoding=\"async\">" ++
            "<img src=\"/media/missing.png\" loading=\"lazy\" decoding=\"async\">",
        site.pages.items[0].output.?,
    );
}

test "a page is rendered again when an image it shows changes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const src = try std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer testing.allocator.free(src);
    const header = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = header ++ "\x00\x00\x01\x00\x00\x00\x01\x00\x08\x06\x00\x00\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "_config.yml", .data = "plugins: [images]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "---\n---\n<img src=\"a.png\" alt=\"a\">" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.html", .data = "---\n---\nplain" });

    var arena1 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena1.deinit();
    const first = try Site.init(arena1.allocator(), io, &.{plugin}, .{ .source = src, .time = 0 });
    try first.build();
    const cache = try hyde.incremental.Cache.fromSite(testing.allocator, first);
    defer cache.deinit(testing.allocator);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = header ++ "\x00\x00\x02\x00\x00\x00\x01\x00\x08\x06\x00\x00\x00" });
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const second = try Site.init(arena2.allocator(), io, &.{plugin}, .{ .source = src, .time = 0 });
    second.cache = cache;
    try second.build();
    try testing.expectEqual(@as(usize, 1), second.changes.?.rendered);
    try testing.expectEqual(@as(usize, 1), second.changes.?.reused);
    const out = try tmp.dir.readFileAlloc(io, "_site/index.html", testing.allocator, .limited(1024));
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("<img src=\"a.png\" alt=\"a\" width=\"512\" height=\"256\">", out);
}
