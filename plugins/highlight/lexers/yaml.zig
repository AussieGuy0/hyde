//! Rouge's YAML lexer (rouge/lexers/yaml.rb).
const std = @import("std");
const l = @import("../lexer.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rc = l.rc;
const rfc = l.rfc;

const Vars = struct {
    indent_stack: std.ArrayList(usize) = .empty,
    next_indent: usize = 0,
    block_scalar_indent: ?usize = null,
};

fn vars(lx: *l.Lex) !*Vars {
    return lx.varsAs(Vars);
}

fn resetIndent(lx: *l.Lex) !void {
    const v = try vars(lx);
    v.indent_stack.clearRetainingCapacity();
    try v.indent_stack.append(lx.a, 0);
    v.next_indent = 0;
    v.block_scalar_indent = null;
}

fn indent(v: *Vars) usize {
    return v.indent_stack.items[v.indent_stack.items.len - 1];
}

/// Returns the text and error parts of an indentation match.
fn saveIndent(lx: *l.Lex, match: []const u8) !struct { []const u8, []const u8 } {
    const v = try vars(lx);
    v.next_indent = match.len;
    if (v.next_indent < indent(v)) {
        while (v.next_indent < indent(v)) _ = v.indent_stack.pop();
        const i = @min(indent(v), match.len);
        return .{ match[0..i], match[i..] };
    }
    return .{ match, "" };
}

fn continueIndent(lx: *l.Lex, match: []const u8) !void {
    const v = try vars(lx);
    v.next_indent += match.len;
}

fn setIndent(lx: *l.Lex, match: []const u8, implicit: bool) !void {
    const v = try vars(lx);
    if (indent(v) < v.next_indent) try v.indent_stack.append(lx.a, v.next_indent);
    if (!implicit) v.next_indent += match.len;
}

const plain_scalar_start = "(?-mix:[^ \\t\\n\\r\\f\\v?:,\\[\\]{}#&*!\\|>'\"%@`])";

fn directive(lx: *l.Lex, m: l.Match, state: []const u8, tok: l.Tok) !void {
    try lx.token(tok, m.text());
    try resetIndent(lx);
    try lx.push(state);
}
fn yamlDirective(lx: *l.Lex, m: l.Match) !void {
    try directive(lx, m, "yaml_directive", .name_tag);
}
fn tagDirective(lx: *l.Lex, m: l.Match) !void {
    try directive(lx, m, "tag_directive", .name_tag);
}
fn docStart(lx: *l.Lex, m: l.Match) !void {
    try directive(lx, m, "block_line", .name_namespace);
}
fn rootIndent(lx: *l.Lex, m: l.Match) !void {
    const parts = try saveIndent(lx, m.text());
    try lx.token(.text, parts[0]);
    try lx.token(.err, parts[1]);
    try lx.push("block_line");
    try lx.push("indentation");
}
fn indentNewline(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.text, m.text());
    lx.pop(2);
}
fn indentSpaces(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.text, m.text());
    try continueIndent(lx, m.text());
}
fn indentIndicator(lx: *l.Lex, m: l.Match) !void {
    try setIndent(lx, m.text(), false);
    try lx.token(.punctuation_indicator, m.text());
}
fn indentEnd(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.text, m.text());
    try continueIndent(lx, m.text());
    lx.pop(1);
}
fn plainInBlock(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.name_variable, m.text());
    try lx.push("plain_scalar_in_block_context");
}
fn mappingKey(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .name_attribute, .punctuation_indicator });
    try setIndent(lx, m.text(), true);
}
fn blockScalar(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation_indicator, m.text());
    try lx.push("block_scalar_content");
    try lx.push("block_scalar_header");
}
fn plainInFlow(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    try lx.push("plain_scalar_in_flow_context");
}
fn scalarBlankLine(lx: *l.Lex, m: l.Match) !void {
    const v = try vars(lx);
    const text = m.text();
    const mark = @min(v.block_scalar_indent orelse text.len, text.len);
    try lx.token(.text, text[0..mark]);
    try lx.token(.name_constant, text[mark..]);
}
fn scalarIndent(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.text, m.text());
    const v = try vars(lx);
    const size = m.text().len;
    const dedent_level = v.block_scalar_indent orelse indent(v);
    if (v.block_scalar_indent == null) v.block_scalar_indent = size;
    if (size < dedent_level) {
        _ = try saveIndent(lx, m.text());
        lx.pop(1);
        try lx.push("indentation");
    }
}
fn scalarHeader(lx: *l.Lex, m: l.Match) !void {
    const v = try vars(lx);
    v.block_scalar_indent = null;
    lx.goto("ignored_line");
    if (m.text().len == 0) return;
    const increment = m.group(2) orelse m.group(3);
    if (increment) |inc| {
        v.block_scalar_indent = indent(v) + (std.fmt.parseInt(usize, inc, 10) catch 0);
    }
    try lx.token(.punctuation_indicator, m.text());
}
fn docBoundary(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    lx.pop(3);
}
fn newLineIndent(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.text, m.text());
    lx.pop(1);
    const v = try vars(lx);
    if (m.text().len <= indent(v)) {
        lx.pop(1);
        _ = try saveIndent(lx, m.text());
        try lx.push("indentation");
    }
}
fn plainNewline(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.text, m.text());
    try lx.push("plain_scalar_in_block_context_new_line");
}
fn yamlVersion(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .text, .num });
    lx.goto("ignored_line");
}
fn tagHandle(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .text, .keyword_type, .text, .keyword_type });
    lx.goto("ignored_line");
}

pub const def = l.Def{
    .tag = "yaml",
    .aliases = &.{"yml"},
    .start = resetIndent,
    .states = &.{
        .{ .name = "basic", .rules = &.{
            r("#.*$", .comment_single),
        } },
        .{ .name = "root", .rules = &.{
            l.mixin("basic"),
            r("\\n+", .text),
            r("[ ]+(?=#|$)", .text),
            rc("^%YAML\\b", yamlDirective),
            rc("^%TAG\\b", tagDirective),
            rc("^(?:---|\\.\\.\\.)(?= |$)", docStart),
            rc("[ ]*(?!\\s|$)", rootIndent),
        } },
        .{ .name = "indentation", .rules = &.{
            rc("\\s*?\\n", indentNewline),
            rc("[ ]+(?=[-:?](?:[ ]|$))", indentSpaces),
            rc("[?:-](?=[ ]|$)", indentIndicator),
            rc("[ ]*", indentEnd),
        } },
        .{ .name = "block_line", .rules = &.{
            rp("[ ]*(?=#|$)", .text),
            r("[ ]+", .text),
            l.mixin("descriptors"),
            l.mixin("block_nodes"),
            l.mixin("flow_nodes"),
            rc("(?=" ++ plain_scalar_start ++ "|[?:-][^ \\t\\n\\r\\f\\v])", plainInBlock),
        } },
        .{ .name = "descriptors", .rules = &.{
            r("!<[0-9A-Za-z;\\/?:@&=+$,_.!~*'()\\[\\]%-]+>", .keyword_type),
            rf(
                \\
                \\          (?:![\w-]+)? # handle
                \\          !(?:[\w;/?:@&=+$,.!~*\'()\[\]%-]*) # suffix
                \\        
            , l.x_, .keyword_type),
            r("&[\\p{L}\\p{Nl}\\p{Nd}_-]+", .name_label),
            r("\\*[\\p{L}\\p{Nl}\\p{Nd}_-]+", .name_variable),
        } },
        .{ .name = "block_nodes", .rules = &.{
            rc("([^#,?\\[\\]{}\"'\\n]+)(:)(?=\\s|$)", mappingKey),
            rc("[\\|>][+-]?", blockScalar),
        } },
        .{ .name = "flow_nodes", .rules = &.{
            rn("\\[", .punctuation_indicator, "flow_sequence"),
            rn("\\{", .punctuation_indicator, "flow_mapping"),
            rn("'", .str_single, "single_quoted_scalar"),
            rn("\"", .str_double, "double_quoted_scalar"),
        } },
        .{ .name = "flow_collection", .rules = &.{
            rf("\\s+", l.m_, .text),
            l.mixin("basic"),
            r("[?:,]", .punctuation_indicator),
            l.mixin("descriptors"),
            l.mixin("flow_nodes"),
            rc("(?=" ++ plain_scalar_start ++ ")", plainInFlow),
        } },
        .{ .name = "flow_sequence", .rules = &.{
            rp("\\]", .punctuation_indicator),
            l.mixin("flow_collection"),
        } },
        .{ .name = "flow_mapping", .rules = &.{
            rp("\\}", .punctuation_indicator),
            l.mixin("flow_collection"),
        } },
        .{ .name = "block_scalar_content", .rules = &.{
            r("\\n+", .text),
            rc("^[ ]+$", scalarBlankLine),
            rc("^[ ]*", scalarIndent),
            r("[^\\n\\r\\f\\v]+", .str),
        } },
        .{ .name = "block_scalar_header", .rules = &.{
            rfc(
                \\
                \\          (
                \\            ([1-9])[+-]? | [+-]?([1-9])?
                \\          )(?=[ ]|$)
                \\        
            , l.x_, scalarHeader),
        } },
        .{ .name = "ignored_line", .rules = &.{
            l.mixin("basic"),
            r("[ ]+", .text),
            rp("\\n", .text),
        } },
        .{ .name = "quoted_scalar_whitespaces", .rules = &.{
            r("^[ ]+", .text),
            r("[ ]+$", .text),
            rf("\\n+", l.m_, .text),
            r("[ ]+", .name_variable),
        } },
        .{ .name = "single_quoted_scalar", .rules = &.{
            l.mixin("quoted_scalar_whitespaces"),
            r("\\\\'", .str_escape),
            rp("'", .str),
            r("[^\\s']+", .str),
        } },
        .{ .name = "double_quoted_scalar", .rules = &.{
            rp("\"", .str),
            l.mixin("quoted_scalar_whitespaces"),
            r("\\\\[0abt\\tn\\nvfre \"\\\\N_LP]", .str_escape),
            r("\\\\(?:x[0-9A-Fa-f]{2}|u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8})", .str_escape),
            r("[^ \\t\\n\\r\\f\\v\"\\\\]+", .str),
        } },
        .{ .name = "plain_scalar_in_block_context_new_line", .rules = &.{
            r("^[ ]+\\n", .text),
            rf("\\n+", l.m_, .text),
            rc("^(?=---|\\.\\.\\.)", docBoundary),
            rc("^[ ]*", newLineIndent),
        } },
        .{ .name = "plain_scalar_in_block_context", .rules = &.{
            rp("[ ]*(?=:[ \\n]|:$)", .text),
            r("[ ]*:\\S+", .str),
            rp("[ ]+(?=#)", .text),
            r("[ ]+$", .text),
            rc("\\n+", plainNewline),
            r("[ ]+", .str),
            r("(true|false|null)\\b", .keyword_constant),
            rp("\\d+(?:\\.\\d+)?(?=(\\r?\\n)| +#)", .num),
            r("[^\\s:]+", .str),
        } },
        .{ .name = "plain_scalar_in_flow_context", .rules = &.{
            rp("[ ]*(?=[,:?\\[\\]{}])", .text),
            rp("[ ]+(?=#)", .text),
            r("^[ ]+", .text),
            r("[ ]+$", .text),
            r("\\n+", .text),
            r("[ ]+", .name_variable),
            r("[^\\s,:?\\[\\]{}]+", .name_variable),
        } },
        .{ .name = "yaml_directive", .rules = &.{
            rc("([ ]+)(\\d+\\.\\d+)", yamlVersion),
        } },
        .{ .name = "tag_directive", .rules = &.{
            rfc(
                \\
                \\          ([ ]+)(!|![\w-]*!) # prefix
                \\          ([ ]+)(!|!?[\w;/?:@&=+$,.!~*'()\[\]%-]+) # tag handle
                \\        
            , l.x_, tagHandle),
        } },
    },
};
