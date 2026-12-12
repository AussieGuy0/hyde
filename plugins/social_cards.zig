//! Social cards: a 1200x630 PNG for each post showing its title, the site's
//! name, a footer and the date, set as the post's `image` so the `seo`
//! plugin writes it as `og:image` (the picture in link previews). A post
//! with its own `image`, or `social_card: false`, is left alone.
//!
//! Configured under `social_cards:` in `_config.yml`, all optional:
//!
//!     social_cards:
//!       collections: [posts]           # which collections get cards
//!       dir: /assets/social-cards      # where the images are written
//!       background: "#ffffff"
//!       color: "#111111"               # the title
//!       muted: "#6b7280"               # the footer and date
//!       accent: "#2563eb"              # the top bar and site name
//!       site_name: My Site             # default: site.title
//!       footer: example.com            # default: site.url's host
//!       title_font: fonts/Bold.ttf     # TrueType (glyf) fonts; default:
//!       text_font: fonts/Regular.ttf   # Noto Sans, Latin characters only
const std = @import("std");
const hyde = @import("hyde");
const font_mod = @import("social_cards/font.zig");
const png = @import("social_cards/png.zig");
const liquid = hyde.liquid;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Site = hyde.Site;
const Document = hyde.Document;
const Font = font_mod.Font;

pub const plugin = hyde.Plugin{
    .names = &.{ "social_cards", "social-cards" },
    .generate = generate,
};

const width = 1200;
const height = 630;
const margin = 80;

const default_title_font = @embedFile("social_cards/NotoSans-Bold.ttf");
const default_text_font = @embedFile("social_cards/NotoSans-Regular.ttf");

const Rgb = [3]u8;

const Style = struct {
    background: Rgb = .{ 0xff, 0xff, 0xff },
    color: Rgb = .{ 0x11, 0x11, 0x11 },
    muted: Rgb = .{ 0x6b, 0x72, 0x80 },
    accent: Rgb = .{ 0x25, 0x63, 0xeb },
    site_name: []const u8 = "",
    footer: []const u8 = "",
    title_font: Font,
    text_font: Font,
    /// A hash of all of the above, for the cache key.
    hash: u64 = 0,
};

/// What a card shows besides the style.
pub const Card = struct {
    title: []const u8,
    date: ?[]const u8,
};

fn generate(site: *Site) !void {
    const a = site.arena;
    const cfg: ?Value.Object = if (site.config.get("social_cards")) |v| if (v == .object) v.object else null else null;
    const get = struct {
        fn f(c: ?Value.Object, key: []const u8) ?Value {
            const o = c orelse return null;
            const v = o.get(key) orelse return null;
            return if (v == .nil) null else v;
        }
    }.f;

    var style: Style = .{
        .title_font = try loadFont(site, get(cfg, "title_font"), default_title_font),
        .text_font = try loadFont(site, get(cfg, "text_font"), default_text_font),
    };
    inline for (.{ "background", "color", "muted", "accent" }) |key| {
        if (get(cfg, key)) |v| {
            const s = try v.toString(a);
            @field(style, key) = parseColor(s) orelse return site.fail("social_cards: invalid colour '{s}' for {s}", .{ s, key });
        }
    }
    style.site_name = if (get(cfg, "site_name")) |v| try v.toString(a) else if (site.config.get("title")) |t| try t.toString(a) else "";
    style.footer = if (get(cfg, "footer")) |v| try v.toString(a) else if (site.config.get("url")) |u| hostOf(try u.toString(a)) else "";
    style.hash = styleHash(&style);

    const dir = std.mem.trimEnd(u8, if (get(cfg, "dir")) |v| try v.toString(a) else "/assets/social-cards", "/");
    var labels = std.ArrayList([]const u8).empty;
    if (get(cfg, "collections")) |v| switch (v) {
        .array => |arr| for (arr) |x| try labels.append(a, try x.toString(a)),
        else => try labels.append(a, try v.toString(a)),
    } else try labels.append(a, "posts");

    var jobs = std.ArrayList(*Job).empty;
    for (labels.items) |label| {
        const c = site.collection(label) orelse {
            site.warn("social_cards: there is no collection '{s}'", .{label});
            continue;
        };
        if (!c.writes()) continue;
        for (c.docs.items) |doc| if (try addCard(site, &style, dir, doc)) |job| try jobs.append(a, job);
    }

    // Draw the cards not in the cache, in parallel.
    var group: std.Io.Group = .init;
    for (jobs.items) |job| group.async(site.io, Job.run, .{job});
    try group.await(site.io);
    defer for (jobs.items) |job| job.arena.deinit();
    for (jobs.items) |job| {
        const image = try a.dupe(u8, try job.image);
        site.extra_files.items[job.file].content = image;
        try site.keepBlob(job.key, image);
    }
}

/// A card to draw, with its own allocator so cards can be drawn at once.
const Job = struct {
    style: *const Style,
    card: Card,
    key: u64,
    /// Its index in `site.extra_files`.
    file: usize,
    arena: std.heap.ArenaAllocator,
    image: anyerror![]const u8 = error.NotDrawn,

    fn run(job: *Job) void {
        job.image = render(job.arena.allocator(), job.style, job.card);
    }
};

/// Give the document a card: from the cache, or as a job to draw it.
fn addCard(site: *Site, style: *const Style, dir: []const u8, doc: *Document) !?*Job {
    const a = site.arena;
    if (doc.data.get("image")) |v| if (v != .nil) return null;
    if (doc.data.get("social_card")) |v| if (v == .bool and !v.bool) return null;
    const raw_title = if (doc.data.get("title")) |t| try t.toString(a) else return null;
    const title = try plainText(a, raw_title);
    // Posts always have a date; other documents when they set one.
    const dated = std.mem.eql(u8, doc.collection.?.label, "posts") or doc.data.get("date") != null;
    var date: ?[]const u8 = null;
    if (dated) if (doc.date) |d| {
        date = try liquid.date.strftime(a, d, "%-d %B %Y");
    };
    const card: Card = .{ .title = title, .date = date };

    var it = (std.unicode.Utf8View.init(title) catch return site.fail("social_cards: the title of {s} is not UTF-8", .{doc.relative_path})).iterator();
    while (it.nextCodepoint()) |cp| if (cp > ' ' and !style.title_font.hasGlyph(cp)) {
        site.warn("social_cards: the title font has no glyph for U+{X:0>4} in the title of {s}", .{ cp, doc.relative_path });
        break;
    };

    var h = std.hash.Wyhash.init(style.hash);
    h.update(title);
    h.update("\x00");
    h.update(date orelse "");
    const key = h.final();

    const url = if (std.mem.endsWith(u8, doc.url, ".html")) doc.url[0 .. doc.url.len - 5] else doc.url;
    const name = try hyde.util.slugify(a, url, .default, true);
    const path = try std.fmt.allocPrint(a, "{s}/{s}.png", .{ dir, if (name.len == 0) "index" else name });
    var obj = Value.Object.init(a);
    try obj.put("path", .{ .string = path });
    try obj.put("width", .{ .integer = width });
    try obj.put("height", .{ .integer = height });
    try doc.data.put("image", .{ .object = obj });

    if (site.cachedBlob(key)) |image| {
        try site.keepBlob(key, image);
        try site.extra_files.append(a, .{ .path = path, .content = image });
        return null;
    }
    try site.extra_files.append(a, .{ .path = path, .content = "" });
    const job = try a.create(Job);
    job.* = .{ .style = style, .card = card, .key = key, .file = site.extra_files.items.len - 1, .arena = .init(std.heap.page_allocator) };
    return job;
}

fn loadFont(site: *Site, path: ?Value, default: []const u8) !Font {
    const data = if (path) |p| blk: {
        const rel = try p.toString(site.arena);
        const full = try std.fs.path.join(site.arena, &.{ site.source, rel });
        break :blk std.Io.Dir.cwd().readFileAlloc(site.io, full, site.arena, .limited(32 << 20)) catch |err|
            return site.fail("social_cards: could not read the font {s}: {s}", .{ full, @errorName(err) });
    } else default;
    return Font.init(data) catch site.fail("social_cards: {s} is not a TrueType font with glyf outlines", .{if (path) |p| try p.toString(site.arena) else "the default font"});
}

fn styleHash(s: *const Style) u64 {
    var h = std.hash.Wyhash.init(1);
    for ([_]Rgb{ s.background, s.color, s.muted, s.accent }) |c| h.update(&c);
    h.update(s.site_name);
    h.update("\x00");
    h.update(s.footer);
    h.update("\x00");
    h.update(s.title_font.data);
    h.update(s.text_font.data);
    return h.final();
}

/// "#rgb" or "#rrggbb".
fn parseColor(s: []const u8) ?Rgb {
    const hex = if (s.len > 0 and s[0] == '#') s[1..] else s;
    var out: Rgb = undefined;
    if (hex.len == 6) {
        for (0..3) |i| out[i] = std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch return null;
    } else if (hex.len == 3) {
        for (0..3) |i| out[i] = (std.fmt.parseInt(u8, hex[i..][0..1], 16) catch return null) * 17;
    } else return null;
    return out;
}

/// "https://example.com/blog" -> "example.com/blog".
fn hostOf(url: []const u8) []const u8 {
    const rest = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    return std.mem.trimEnd(u8, rest, "/");
}

/// The title as text with smart punctuation: what `smartify` makes of it,
/// without the HTML.
fn plainText(a: Allocator, s: []const u8) ![]const u8 {
    const html = try hyde.markdown.smartypants(a, s);
    return hyde.links.decodeEntities(a, try hyde.util.stripHtml(a, html));
}

// ------------------------------------------------------------------ drawing

/// Ink for text: palette entries ramping from the background to a colour.
const Ink = enum(u8) { accent, color, muted };

/// Coverage levels per ink: the background plus three ramps of 85 fill
/// the 256 colours of a palette.
const levels = 85;

/// The card, as palette indexes: 0 is the background, and ink `i` at
/// coverage `k` (1..levels) is `1 + i * levels + k - 1`.
const Image = struct {
    pixels: []u8,

    fn fillRect(self: Image, x0: usize, y0: usize, x1: usize, y1: usize, ink: Ink) void {
        for (y0..y1) |y| @memset(self.pixels[y * width + x0 .. y * width + x1], index(ink, levels));
    }

    fn index(ink: Ink, k: usize) u8 {
        return @intCast(1 + @backingInt(ink) * levels + k - 1);
    }
};

fn palette(style: *const Style) [256][3]u8 {
    var p: [256][3]u8 = undefined;
    p[0] = style.background;
    for ([_]Rgb{ style.accent, style.color, style.muted }, 0..) |fg, i| {
        for (1..levels + 1) |k| {
            const c = @as(f32, @floatFromInt(k)) / levels;
            for (0..3) |ch| p[1 + i * levels + k - 1][ch] = blend(style.background[ch], fg[ch], c);
        }
    }
    return p;
}

fn scaleOf(f: *const Font, size: f32) f32 {
    return size / f.units_per_em;
}

fn textWidth(f: *const Font, text: []const u8, size: f32) f32 {
    var w: f32 = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| w += f.advance(f.glyphIndex(cp));
    return w * scaleOf(f, size);
}

/// Draw `text` with its left end at `x` on the baseline `y`.
fn drawText(a: Allocator, img: Image, f: *const Font, text: []const u8, size: f32, x: f32, y: f32, ink: Ink) !void {
    const s = scaleOf(f, size);
    const pad = 4;
    const top: f32 = @max(0, @floor(y - f.ascender * s) - pad);
    const bottom: f32 = @min(height, @ceil(y - f.descender * s) + pad);
    const left: f32 = @max(0, @floor(x) - pad);
    const right: f32 = @min(width, @ceil(x + textWidth(f, text, size)) + pad);
    if (bottom <= top or right <= left) return;
    var path: font_mod.Path = .{};
    defer path.lines.deinit(a);
    var pen = x - left;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| {
        const g = f.glyphIndex(cp);
        try f.outline(a, g, .{ s, 0, 0, -s, pen, y - top }, &path);
        pen += f.advance(g) * s;
    }
    const cw: usize = @intFromFloat(right - left);
    const ch: usize = @intFromFloat(bottom - top);
    var canvas = try font_mod.Canvas.init(a, cw, ch);
    defer canvas.deinit(a);
    canvas.fill(&path);
    const cov = canvas.coverage();
    const ox: usize = @intFromFloat(left);
    const oy: usize = @intFromFloat(top);
    for (0..ch) |cy| for (0..cw) |cx| {
        const k: usize = @intFromFloat(@round(cov[cy * cw + cx] * levels));
        if (k == 0) continue;
        img.pixels[(oy + cy) * width + ox + cx] = Image.index(ink, k);
    };
}

/// Mix in linear light, so light text on dark doesn't look thin.
fn blend(bg: u8, fg: u8, c: f32) u8 {
    const lb = toLinear(bg);
    const lf = toLinear(fg);
    return fromLinear(lb + (lf - lb) * c);
}

fn toLinear(v: u8) f32 {
    const f = @as(f32, @floatFromInt(v)) / 255;
    return if (f <= 0.04045) f / 12.92 else std.math.pow(f32, (f + 0.055) / 1.055, 2.4);
}

fn fromLinear(l: f32) u8 {
    const f = if (l <= 0.0031308) l * 12.92 else 1.055 * std.math.pow(f32, l, 1.0 / 2.4) - 0.055;
    return @intFromFloat(std.math.clamp(@round(f * 255), 0, 255));
}

/// Break text into lines no wider than `max` (breaking inside a word only
/// when the word alone is wider).
fn wrap(a: Allocator, f: *const Font, text: []const u8, size: f32, max: f32) ![]const []const u8 {
    var lines = std.ArrayList([]const u8).empty;
    var line = std.ArrayList(u8).empty;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        const candidate = if (line.items.len == 0) word else try std.fmt.allocPrint(a, "{s} {s}", .{ line.items, word });
        if (textWidth(f, candidate, size) <= max) {
            line = .fromOwnedSlice(try a.dupe(u8, candidate));
            continue;
        }
        if (line.items.len > 0) try lines.append(a, line.items);
        line = .empty;
        // A word wider than a line: split it by characters.
        var rest = word;
        while (textWidth(f, rest, size) > max) {
            var cut: usize = 0;
            var it = std.unicode.Utf8View.initUnchecked(rest).iterator();
            while (it.nextCodepointSlice()) |cs| {
                const end = cut + cs.len;
                if (cut > 0 and textWidth(f, rest[0..end], size) > max) break;
                cut = end;
            }
            try lines.append(a, rest[0..cut]);
            rest = rest[cut..];
        }
        try line.appendSlice(a, rest);
    }
    if (line.items.len > 0) try lines.append(a, line.items);
    return lines.items;
}

pub fn render(a: Allocator, style: *const Style, card: Card) ![]u8 {
    const pixels = try a.alloc(u8, width * height);
    defer a.free(pixels);
    @memset(pixels, 0);
    const img: Image = .{ .pixels = pixels };
    img.fillRect(0, 0, width, 14, .accent);

    const text_w: f32 = width - 2 * margin;
    const tf = &style.text_font;
    if (style.site_name.len > 0) try drawText(a, img, tf, style.site_name, 34, margin, margin + 40, .accent);

    // The title: the largest size that fits the space between the site
    // name and the footer, down to a minimum, then cut short with "…".
    const title_top: f32 = margin + 90;
    const title_bottom: f32 = height - margin - 90;
    const ttf = &style.title_font;
    var size: f32 = 84;
    var lines: []const []const u8 = &.{};
    while (true) : (size -= 4) {
        lines = try wrap(a, ttf, card.title, size, text_w);
        if (@as(f32, @floatFromInt(lines.len)) * size * 1.2 <= title_bottom - title_top or size <= 44) break;
    }
    const line_h = size * 1.2;
    const max_lines: usize = @intFromFloat(@max(1, @floor((title_bottom - title_top) / line_h)));
    if (lines.len > max_lines) {
        const kept = try a.dupe([]const u8, lines[0..max_lines]);
        var last = kept[max_lines - 1];
        while (last.len > 0 and textWidth(ttf, try std.fmt.allocPrint(a, "{s}…", .{last}), size) > text_w) {
            last = last[0 .. last.len - (std.unicode.utf8ByteSequenceLength(last[last.len - 1]) catch 1)];
            while (last.len > 0 and last[last.len - 1] & 0xC0 == 0x80) last = last[0 .. last.len - 1];
        }
        kept[max_lines - 1] = try std.fmt.allocPrint(a, "{s}…", .{std.mem.trimEnd(u8, last, " ")});
        lines = kept;
    }
    const s = scaleOf(ttf, size);
    const block_h = @as(f32, @floatFromInt(lines.len)) * line_h;
    var baseline = title_top + (title_bottom - title_top - block_h) / 2 + (line_h - (ttf.ascender - ttf.descender) * s) / 2 + ttf.ascender * s;
    for (lines) |l| {
        try drawText(a, img, ttf, l, size, margin, baseline, .color);
        baseline += line_h;
    }

    const footer_y: f32 = height - margin + 6;
    if (style.footer.len > 0) try drawText(a, img, tf, style.footer, 30, margin, footer_y, .muted);
    if (card.date) |d| try drawText(a, img, tf, d, 30, width - margin - textWidth(tf, d, 30), footer_y, .muted);
    const colors = palette(style);
    return png.encode(a, width, height, &colors, pixels);
}

test {
    _ = font_mod;
    _ = png;
}

test "colours" {
    try std.testing.expectEqual(Rgb{ 0x12, 0xab, 0xff }, parseColor("#12abff").?);
    try std.testing.expectEqual(Rgb{ 0xff, 0x00, 0x88 }, parseColor("f08").?);
    try std.testing.expect(parseColor("#12345") == null);
}

test "wraps a title to the width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const f = try Font.init(default_title_font);
    const lines = try wrap(arena.allocator(), &f, "How I'm learning Clojure in 2024", 84, 600);
    try std.testing.expect(lines.len >= 2);
    for (lines) |l| try std.testing.expect(textWidth(&f, l, 84) <= 600);
    const long = try wrap(arena.allocator(), &f, "Supercalifragilisticexpialidocious", 84, 300);
    try std.testing.expect(long.len >= 3);
}

test "renders a card" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const style: Style = .{
        .title_font = try Font.init(default_title_font),
        .text_font = try Font.init(default_text_font),
        .site_name = "Example",
        .footer = "example.com",
    };
    const long = "A very long title that goes on and on, far longer than any card has room for, so it has to be cut short somewhere near the end of the last line it gets";
    for ([_][]const u8{ "Hello, world", long }) |title| {
        const image = try render(a, &style, .{ .title = title, .date = "1 January 2024" });
        try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", image[0..8]);
        try std.testing.expectEqual(@as(u32, width), std.mem.readInt(u32, image[16..20], .big));
    }
}
