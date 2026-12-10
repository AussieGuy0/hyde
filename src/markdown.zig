//! Markdown to HTML: CommonMark, parsed and rendered by zmark, with smart
//! punctuation and GitHub-style heading ids. Raw HTML passes through as
//! written. Code blocks and code spans go to the site's code highlighter
//! when it has one.
const std = @import("std");
const zmark = @import("zmark");
const plugin = @import("plugin.zig");
const Allocator = std.mem.Allocator;
const Node = zmark.node.Node;

pub const Options = struct {
    highlighter: ?plugin.CodeHighlighter = null,
};

/// Liquid's `highlighter_prefix` and `highlighter_suffix` in Markdown pages.
/// They make `{% highlight %}` output an HTML comment to CommonMark, which,
/// unlike other HTML blocks, keeps going past blank lines in the code. The
/// markers are removed before rendering. (The highlighter escapes `>`, so
/// the code can't end the comment early.)
pub const raw_open = "\n<!--hyde:raw\n";
pub const raw_close = "\nhyde:raw-->\n";

pub fn render(a: Allocator, source: []const u8, options: Options) ![]const u8 {
    var parser = try zmark.Parser.initWithOptions(a, .{ .smart = true });
    defer parser.deinit();
    const doc = try parser.parse(source);
    try prepare(a, doc, options);
    var renderer = try zmark.html.HtmlRenderer.initWithOptions(a, .{ .unsafe = true, .heading_ids = true });
    defer renderer.deinit();
    return renderer.render(doc);
}

/// Swap highlighted code in as raw HTML, and unwrap `{% highlight %}` output.
fn prepare(a: Allocator, doc: *Node, options: Options) !void {
    var it = doc.descendants();
    while (it.next()) |n| switch (n.type) {
        .code_block => {
            const h = options.highlighter orelse continue;
            // Highlighters (like Rouge) expect the code's last newline.
            const lit = n.literal orelse "";
            const code = if (lit.len == 0 or std.mem.endsWith(u8, lit, "\n")) lit else try std.mem.concat(a, u8, &.{ lit, "\n" });
            const html = try h.block(h.data, a, language(n), code) orelse continue;
            n.type = .html_block;
            n.literal = std.mem.trimEnd(u8, html, "\n");
        },
        .code => {
            const h = options.highlighter orelse continue;
            const span = h.span orelse continue;
            // Code in a heading stays plain, so it counts towards the id.
            if (inHeading(n)) continue;
            n.type = .html_inline;
            n.literal = try span(h.data, a, n.literal orelse "");
        },
        .html_block => {
            const lit = n.literal orelse continue;
            const open = raw_open[1..];
            const close = raw_close[0 .. raw_close.len - 1];
            if (std.mem.startsWith(u8, lit, open) and std.mem.endsWith(u8, lit, close)) {
                n.literal = lit[open.len .. lit.len - close.len];
            }
        },
        else => {},
    };
}

/// A fenced code block's language: the first word of its info string.
fn language(n: *Node) ?[]const u8 {
    const info = n.blk().code_info orelse return null;
    var words = std.mem.tokenizeAny(u8, info, " \t");
    return words.next();
}

fn inHeading(n: *Node) bool {
    var p = n.parent;
    while (p) |node| : (p = node.parent) {
        if (node.type == .heading) return true;
    }
    return false;
}

/// Jekyll's `smartify`: smart punctuation for text, as HTML. Markdown syntax
/// in the text is left alone.
pub fn smartypants(a: Allocator, s: []const u8) ![]const u8 {
    // Escape every punctuation character that smart punctuation doesn't
    // use, so none of it is read as markup.
    var escaped = std.ArrayList(u8).empty;
    for (s) |c| {
        if (std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ' and c != '\'' and c != '"' and c != '-' and c != '.') try escaped.append(a, '\\');
        try escaped.append(a, c);
    }
    const html = try render(a, escaped.items, .{});
    // Drop the paragraph tags.
    var out = std.ArrayList(u8).empty;
    var lines = std.mem.splitSequence(u8, std.mem.trimEnd(u8, html, "\n"), "</p>\n<p>");
    var first = true;
    while (lines.next()) |part| {
        if (!first) try out.appendSlice(a, "\n\n");
        first = false;
        var p = part;
        if (std.mem.startsWith(u8, p, "<p>")) p = p[3..];
        if (std.mem.endsWith(u8, p, "</p>")) p = p[0 .. p.len - 4];
        try out.appendSlice(a, p);
    }
    return out.items;
}

const testing = std.testing;

test "render basics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const html = try render(a, "# Hello World\nIt's *text*... -- ok\n\n- a\n- b\n\n<div class=\"x\">raw</div>\n", .{});
    try testing.expectEqualStrings(
        "<h1 id=\"hello-world\">Hello World</h1>\n<p>It\u{2019}s <em>text</em>\u{2026} \u{2013} ok</p>\n<ul>\n<li>a</li>\n<li>b</li>\n</ul>\n<div class=\"x\">raw</div>\n",
        html,
    );
}

const TestHighlighter = struct {
    fn block(_: ?*anyopaque, a: Allocator, lang: ?[]const u8, code: []const u8) anyerror!?[]const u8 {
        const l = lang orelse return null;
        return try std.fmt.allocPrint(a, "<pre class=\"{s}\">{s}</pre>\n", .{ l, std.mem.trimEnd(u8, code, "\n") });
    }
    fn span(_: ?*anyopaque, a: Allocator, code: []const u8) anyerror![]const u8 {
        return std.fmt.allocPrint(a, "<code class=\"hl\">{s}</code>", .{code});
    }
    const h: plugin.CodeHighlighter = .{ .block = block, .span = span };
};

test "code goes to the highlighter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const html = try render(a, "```java\nint x;\n```\n\n```\nplain\n```\n\nSome `code`.\n\n## The `x` heading\n", .{ .highlighter = TestHighlighter.h });
    try testing.expectEqualStrings(
        "<pre class=\"java\">int x;</pre>\n<pre><code>plain\n</code></pre>\n<p>Some <code class=\"hl\">code</code>.</p>\n<h2 id=\"the-x-heading\">The <code>x</code> heading</h2>\n",
        html,
    );
}

test "highlight tag output survives blank lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "Before" ++ raw_open ++ "<figure><pre><code>a\n\nb</code></pre></figure>" ++ raw_close ++ "After\n";
    try testing.expectEqualStrings(
        "<p>Before</p>\n<figure><pre><code>a\n\nb</code></pre></figure>\n<p>After</p>\n",
        try render(a, source, .{}),
    );
}

test "smartypants" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("I\u{2019}ve \u{201C}*x*\u{201D} &lt;b&gt; \u{2014} ok", try smartypants(a, "I've \"*x*\" <b> --- ok"));
}
