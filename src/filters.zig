//! Jekyll's Liquid filters (those zliquid doesn't provide).
const std = @import("std");
const liquid = @import("zliquid");
const util = @import("util.zig");
const site_mod = @import("site.zig");
const Site = site_mod.Site;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Context = liquid.Context;
const Expression = liquid.Expression;

pub fn register(site: *Site) !void {
    const list = [_]struct { []const u8, liquid.CustomFilterFn }{
        .{ "relative_url", relativeUrl },
        .{ "absolute_url", absoluteUrl },
        .{ "asset_url", assetUrl },
        .{ "date_to_xmlschema", dateToXmlschema },
        .{ "date_to_rfc822", dateToRfc822 },
        .{ "xml_escape", xmlEscape },
        .{ "cgi_escape", cgiEscape },
        .{ "uri_escape", uriEscape },
        .{ "normalize_whitespace", normalizeWhitespace },
        .{ "number_of_words", numberOfWords },
        .{ "jsonify", jsonify },
        .{ "smartify", smartify },
        .{ "markdownify", markdownify },
        .{ "slugify", slugifyFilter },
        .{ "array_to_sentence_string", arrayToSentenceString },
        .{ "group_by_exp", groupByExp },
        .{ "where_exp", whereExp },
        .{ "find_exp", findExp },
        .{ "inspect", inspect },
        .{ "to_integer", toInteger },
        .{ "push", push },
        .{ "pop", pop },
        .{ "shift", shift },
        .{ "unshift", unshift },
    };
    for (list) |f| try site.registerFilter(f[0], f[1]);
}

/// The site being rendered, from the `site` variable.
pub fn siteOf(ctx: *const Context) *Site {
    const v = ctx.get("site").?;
    return @ptrCast(@alignCast(@constCast(v.drop.ptr)));
}

fn arg(ctx: *const Context, args: []Expression, i: usize) !Value {
    if (i >= args.len) return .nil;
    return ctx.evaluate(args[i]);
}

fn str(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => v.toString(a),
    };
}

fn ensureLeadingSlash(a: Allocator, s: []const u8) ![]const u8 {
    if (s.len == 0 or s[0] == '/') return s;
    return std.fmt.allocPrint(a, "/{s}", .{s});
}

/// Percent-encode characters not allowed in a URI (as Addressable's
/// normalization does for the common cases).
fn normalizeUri(a: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    for (s) |c| {
        const keep = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~!$&'()*+,;=:@/?#%[]", c) != null;
        if (keep) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.items;
}

fn relativeUrlOf(a: Allocator, site: *Site, input: []const u8) ![]const u8 {
    const base = std.mem.trimEnd(u8, site.baseurl(), "/");
    const joined = try std.fmt.allocPrint(a, "{s}{s}", .{ try ensureLeadingSlash(a, base), try ensureLeadingSlash(a, input) });
    return normalizeUri(a, joined);
}

fn isAbsoluteUri(s: []const u8) bool {
    // scheme ":" ...
    var i: usize = 0;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '+' or s[i] == '-' or s[i] == '.')) i += 1;
    return i > 0 and i < s.len and s[i] == ':' and std.ascii.isAlphabetic(s[0]);
}

fn relativeUrl(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = args;
    if (value == .nil) return .nil;
    return .{ .string = try relativeUrlOf(a, siteOf(ctx), try str(a, value)) };
}

pub fn absoluteUrlOf(a: Allocator, site: *Site, input: []const u8) ![]const u8 {
    if (isAbsoluteUri(input)) return input;
    const site_url = if (site.config.get("url")) |u| try str(a, u) else "";
    const rel = try relativeUrlOf(a, site, input);
    if (site_url.len == 0) return rel;
    return normalizeUri(a, try std.fmt.allocPrint(a, "{s}{s}", .{ site_url, rel }));
}

fn absoluteUrl(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = args;
    if (value == .nil) return .nil;
    var input = value;
    if (value == .drop) if (try value.drop.property(a, "url")) |u| {
        input = u;
    };
    return .{ .string = try absoluteUrlOf(a, siteOf(ctx), try str(a, input)) };
}

/// `asset_url`: a static file's `relative_url` with a hash of its content
/// appended (`/css/a.css?v=1a2b3c4d`), so browsers fetch it again exactly
/// when it changes. It is an error if no static file has that path.
fn assetUrl(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = args;
    if (value == .nil) return .nil;
    const site = siteOf(ctx);
    const input = try str(a, value);
    const path = try util.unescapePath(a, try ensureLeadingSlash(a, input));
    const h = try site.assetHash(path) orelse {
        try ctx.setErrorDetail("asset_url: no static file at '{s}'", .{path});
        return error.AssetNotFound;
    };
    if (site.tracking) |d| try d.addAsset(site.arena, path, h);
    return .{ .string = try std.fmt.allocPrint(a, "{s}?v={x:0>8}", .{ try relativeUrlOf(a, site, input), @as(u32, @truncate(h)) }) };
}

fn toTime(ctx: *const Context, v: Value) ?util.Time {
    return liquid.date.toTime(v, ctx.now);
}

fn dateFormat(a: Allocator, ctx: *const Context, value: Value, fmt: []const u8) !Value {
    const t = toTime(ctx, value) orelse return value;
    return .{ .string = try liquid.date.strftime(a, t, fmt) };
}

fn dateToXmlschema(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = args;
    return dateFormat(a, ctx, value, "%Y-%m-%dT%H:%M:%S%:z");
}

fn dateToRfc822(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = args;
    return dateFormat(a, ctx, value, "%a, %d %b %Y %H:%M:%S %z");
}

/// Jekyll's `xml_escape`: escape &, <, > and " (as XML attribute text).
pub fn xmlEscapeString(a: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&apos;"),
        else => try out.append(a, c),
    };
    return out.items;
}

fn xmlEscape(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    return .{ .string = try xmlEscapeString(a, try str(a, value)) };
}

fn cgiEscape(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    const s = try str(a, value);
    var out = std.ArrayList(u8).empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '*' or c == '-' or c == '.' or c == '_') {
            try out.append(a, c);
        } else if (c == ' ') {
            try out.append(a, '+');
        } else try out.print(a, "%{X:0>2}", .{c});
    }
    return .{ .string = out.items };
}

pub fn uriEscapeString(a: Allocator, s: []const u8) ![]const u8 {
    return normalizeUri(a, s);
}

fn uriEscape(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    return .{ .string = try normalizeUri(a, try str(a, value)) };
}

pub fn normalizeWhitespaceString(a: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    var in_ws = false;
    for (s) |c| {
        if (std.ascii.isWhitespace(c)) {
            if (!in_ws) try out.append(a, ' ');
            in_ws = true;
        } else {
            try out.append(a, c);
            in_ws = false;
        }
    }
    return std.mem.trim(u8, out.items, " ");
}

fn normalizeWhitespace(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    return .{ .string = try normalizeWhitespaceString(a, try str(a, value)) };
}

fn numberOfWords(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    var it = std.mem.tokenizeAny(u8, try str(a, value), " \t\r\n");
    var n: i64 = 0;
    while (it.next()) |_| n += 1;
    return .{ .integer = n };
}

/// Write a value as JSON (Ruby's `to_json`).
pub fn writeJson(a: Allocator, w: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .nil => try w.appendSlice(a, "null"),
        .bool => |b| try w.appendSlice(a, if (b) "true" else "false"),
        .integer => |n| try w.print(a, "{d}", .{n}),
        .float => |f| {
            var buf: std.Io.Writer.Allocating = .init(a);
            try liquid.Value.writeString(.{ .float = f }, &buf.writer);
            try w.appendSlice(a, buf.written());
        },
        .string => |s| try writeJsonString(a, w, s),
        .array => |arr| {
            try w.append(a, '[');
            for (arr, 0..) |item, i| {
                if (i > 0) try w.append(a, ',');
                try writeJson(a, w, item);
            }
            try w.append(a, ']');
        },
        .object => |obj| {
            try w.append(a, '{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try w.append(a, ',');
                first = false;
                try writeJsonString(a, w, e.key_ptr.*);
                try w.append(a, ':');
                try writeJson(a, w, e.value_ptr.*);
            }
            try w.append(a, '}');
        },
        .drop => |d| {
            var buf: std.Io.Writer.Allocating = .init(a);
            if (d.vtable.write) |f| try f(d.ptr, &buf.writer);
            try writeJsonString(a, w, buf.written());
        },
    }
}

/// A JSON string as Ruby's JSON generator writes it (non-ASCII kept as is,
/// "/" not escaped).
pub fn writeJsonString(a: Allocator, w: *std.ArrayList(u8), s: []const u8) !void {
    try w.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try w.appendSlice(a, "\\\""),
        '\\' => try w.appendSlice(a, "\\\\"),
        '\n' => try w.appendSlice(a, "\\n"),
        '\r' => try w.appendSlice(a, "\\r"),
        '\t' => try w.appendSlice(a, "\\t"),
        8 => try w.appendSlice(a, "\\b"),
        12 => try w.appendSlice(a, "\\f"),
        0...7, 11, 14...31 => try w.print(a, "\\u{x:0>4}", .{c}),
        else => try w.append(a, c),
    };
    try w.append(a, '"');
}

fn jsonify(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    var out = std.ArrayList(u8).empty;
    try writeJson(a, &out, value);
    return .{ .string = out.items };
}

fn smartify(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    if (value == .nil) return .nil;
    return .{ .string = try @import("markdown.zig").smartypants(a, try str(a, value)) };
}

fn markdownify(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = args;
    const site = siteOf(ctx);
    const out = try site.markdownify(try str(a, value));
    return .{ .string = out };
}

fn slugifyFilter(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    if (value == .nil) return .nil;
    const mode_v = try arg(ctx, args, 0);
    const mode_s = if (mode_v == .nil) "default" else try str(a, mode_v);
    const mode: util.SlugMode = std.meta.stringToEnum(util.SlugMode, mode_s) orelse .default;
    return .{ .string = try util.slugify(a, try str(a, value), mode, false) };
}

fn arrayToSentenceString(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    const conn_v = try arg(ctx, args, 0);
    const connector = if (conn_v == .nil) "and" else try str(a, conn_v);
    if (value != .array) return value;
    const arr = value.array;
    var out = std.ArrayList(u8).empty;
    switch (arr.len) {
        0 => {},
        1 => try out.appendSlice(a, try str(a, arr[0])),
        2 => try out.print(a, "{s} {s} {s}", .{ try str(a, arr[0]), connector, try str(a, arr[1]) }),
        else => {
            for (arr[0 .. arr.len - 1]) |item| try out.print(a, "{s}, ", .{try str(a, item)});
            try out.print(a, "{s} {s}", .{ connector, try str(a, arr[arr.len - 1]) });
        },
    }
    return .{ .string = out.items };
}

/// Evaluate a Liquid expression (with filters) with `variable` bound to
/// `item`, as Jekyll's `*_exp` filters do.
fn evalWith(a: Allocator, ctx: *const Context, variable: []const u8, item: Value, expr: []const u8, condition: bool) !Value {
    const site = siteOf(ctx);
    var tmpl = liquid.Template.init(a);
    for (site.filters.items) |f| try tmpl.registerFilter(f.name, f.filter);
    const source = if (condition)
        try std.fmt.allocPrint(a, "{{% if {s} %}}true{{% endif %}}", .{expr})
    else
        try std.fmt.allocPrint(a, "{{{{ {s} }}}}", .{expr});
    try tmpl.parse(source);
    var inner = try Context.init(a);
    inner.now = ctx.now;
    inner.globals = ctx.globals;
    for ([_][]const u8{ "site", "page", "layout", "content" }) |k| if (ctx.get(k)) |v| try inner.set(k, v);
    try inner.set(variable, item);
    const out = try tmpl.renderWithContext(a, &inner);
    if (condition) return .{ .bool = out.len > 0 };
    return .{ .string = out };
}

fn groupByExp(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    const variable = try str(a, try arg(ctx, args, 0));
    const expr = try str(a, try arg(ctx, args, 1));
    const items = switch (value) {
        .array => |arr| arr,
        .drop => |d| (try d.items(a)) orelse return value,
        else => return value,
    };
    var names = std.ArrayList(Value).empty;
    var groups = std.ArrayList(std.ArrayList(Value)).empty;
    for (items) |item| {
        const key = try evalWith(a, ctx, variable, item, expr, false);
        for (names.items, 0..) |n, i| {
            if (n.equals(key)) {
                try groups.items[i].append(a, item);
                break;
            }
        } else {
            try names.append(a, key);
            var g = std.ArrayList(Value).empty;
            try g.append(a, item);
            try groups.append(a, g);
        }
    }
    const out = try a.alloc(Value, names.items.len);
    for (names.items, groups.items, 0..) |n, g, i| {
        var obj = Value.Object.init(a);
        try obj.put("name", n);
        try obj.put("items", .{ .array = g.items });
        try obj.put("size", .{ .integer = @intCast(g.items.len) });
        out[i] = .{ .object = obj };
    }
    return .{ .array = out };
}

fn whereExp(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    const variable = try str(a, try arg(ctx, args, 0));
    const expr = try str(a, try arg(ctx, args, 1));
    const items = switch (value) {
        .array => |arr| arr,
        .drop => |d| (try d.items(a)) orelse return value,
        else => return value,
    };
    var out = std.ArrayList(Value).empty;
    for (items) |item| {
        if ((try evalWith(a, ctx, variable, item, expr, true)).bool) try out.append(a, item);
    }
    return .{ .array = out.items };
}

fn findExp(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    const r = try whereExp(a, ctx, value, args);
    if (r == .array and r.array.len > 0) return r.array[0];
    return .nil;
}

fn inspect(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    var buf: std.Io.Writer.Allocating = .init(a);
    try value.writeInspect(&buf.writer);
    return .{ .string = try util.escapeHtml(a, buf.written()) };
}

fn toInteger(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = ctx;
    _ = args;
    return switch (value) {
        .integer => value,
        .float => |f| .{ .integer = @intFromFloat(@trunc(f)) },
        .bool => |b| .{ .integer = @intFromBool(b) },
        .string => |s| .{ .integer = std.fmt.parseInt(i64, std.mem.trim(u8, s, " "), 10) catch 0 },
        else => blk: {
            _ = a;
            break :blk .{ .integer = 0 };
        },
    };
}

fn push(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    if (value != .array) return value;
    const out = try a.alloc(Value, value.array.len + 1);
    @memcpy(out[0..value.array.len], value.array);
    out[value.array.len] = try arg(ctx, args, 0);
    return .{ .array = out };
}

fn unshift(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    if (value != .array) return value;
    const out = try a.alloc(Value, value.array.len + 1);
    @memcpy(out[1..], value.array);
    out[0] = try arg(ctx, args, 0);
    return .{ .array = out };
}

fn countArg(ctx: *const Context, args: []Expression) !usize {
    const n = try arg(ctx, args, 0);
    return if (n == .integer and n.integer >= 0) @intCast(n.integer) else 1;
}

fn pop(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = a;
    if (value != .array) return value;
    const n = @min(try countArg(ctx, args), value.array.len);
    return .{ .array = value.array[0 .. value.array.len - n] };
}

fn shift(a: Allocator, ctx: *const Context, value: Value, args: []Expression) anyerror!Value {
    _ = a;
    if (value != .array) return value;
    const n = @min(try countArg(ctx, args), value.array.len);
    return .{ .array = value.array[n..] };
}
