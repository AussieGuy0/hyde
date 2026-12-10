//! Syntax highlighting as Jekyll does it with Rouge: fenced code blocks
//! and code spans in markdown (kramdown's Rouge highlighter) and the
//! `{% highlight lang %}` tag. The lexers in `highlight/lexers/` are ports
//! of Rouge's, so the output has the same spans and classes.
//!
//! Enabled when `highlighter: rouge` (the default).
const std = @import("std");
const hyde = @import("hyde");
const liquid = hyde.liquid;
const Allocator = std.mem.Allocator;
const Site = hyde.Site;
pub const lexer = @import("highlight/lexer.zig");
pub const lexers = @import("highlight/lexers.zig");

pub const plugin = hyde.Plugin{
    .names = &.{ "highlight", "rouge" },
    .enabled = enabled,
    .setup = setup,
};

fn enabled(site: *Site) bool {
    const h = site.config.get("highlighter") orelse return true;
    return h == .string and std.mem.eql(u8, h.string, "rouge");
}

const State = struct {
    site: *Site,
    engine: lexer.Engine,
};

fn setup(site: *Site) !void {
    const st = try site.arena.create(State);
    st.* = .{ .site = site, .engine = .{ .a = site.arena } };
    site.code_highlighter = .{ .data = st, .block = block, .span = span };
    try site.registerTag("highlight", .{ .data = st, .block = true, .render = highlightTag });
}

/// Rouge-formatted HTML for `code`, or null if there is no lexer for `lang`.
pub fn highlight(a: Allocator, engine: *lexer.Engine, lang: []const u8, code: []const u8) !?[]const u8 {
    const def = lexers.find(lang) orelse return null;
    const tokens = try lexer.lex(a, engine, def, code);
    return try lexer.formatHtml(a, tokens);
}

/// kramdown's `syntax_highlighter_opts`: `default_lang` (plaintext) and
/// `guess_lang` (true) as Jekyll sets them.
fn block(data: ?*anyopaque, a: Allocator, lang: ?[]const u8, code: []const u8) anyerror!?[]const u8 {
    const st: *State = @ptrCast(@alignCast(data.?));
    const name = lang orelse "plaintext";
    const html = (try highlight(a, &st.engine, name, code)) orelse return null;
    return try std.fmt.allocPrint(a, "<div class=\"language-{s} highlighter-rouge\"><div class=\"highlight\"><pre class=\"highlight\"><code>{s}</code></pre></div></div>\n", .{ name, html });
}

fn span(data: ?*anyopaque, a: Allocator, code: []const u8) anyerror![]const u8 {
    const st: *State = @ptrCast(@alignCast(data.?));
    const html = (try highlight(a, &st.engine, "plaintext", code)).?;
    return std.fmt.allocPrint(a, "<code class=\"language-plaintext highlighter-rouge\">{s}</code>", .{html});
}

/// `{% highlight lang [linenos] %}`: Jekyll's HighlightBlock.
fn highlightTag(data: ?*anyopaque, a: Allocator, ctx: *liquid.Context, markup: []const u8, body: ?[]const u8) anyerror![]const u8 {
    const st: *State = @ptrCast(@alignCast(data.?));
    const trimmed = std.mem.trim(u8, markup, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    const lang = try std.ascii.allocLowerString(a, trimmed[0..end]);
    if (lang.len == 0) return error.HighlightSyntax;
    var code = body orelse "";
    // LEADING_OR_TRAILING_LINE_TERMINATORS
    code = std.mem.trimStart(u8, code, "\r\n");
    code = std.mem.trimEnd(u8, code, "\r\n");
    const html = (try highlight(a, &st.engine, lang, code)) orelse (try highlight(a, &st.engine, "plaintext", code)).?;
    const chomped = if (std.mem.endsWith(u8, html, "\n")) html[0 .. html.len - 1] else html;
    const prefix = valueString(a, ctx.get("highlighter_prefix"));
    const suffix = valueString(a, ctx.get("highlighter_suffix"));
    const css_lang = try a.dupe(u8, lang);
    std.mem.replaceScalar(u8, css_lang, '+', '-');
    return std.fmt.allocPrint(a, "{s}<figure class=\"highlight\"><pre><code class=\"language-{s}\" data-lang=\"{s}\">{s}</code></pre></figure>{s}", .{ prefix, css_lang, lang, chomped, suffix });
}

fn valueString(a: Allocator, v: ?liquid.Value) []const u8 {
    const val = v orelse return "";
    if (val == .nil) return "";
    return val.toString(a) catch "";
}

test {
    _ = lexer;
    _ = lexers;
    _ = @import("highlight/regex.zig");
}
