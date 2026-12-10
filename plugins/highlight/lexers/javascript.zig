//! Rouge's JavaScript lexer (rouge/lexers/javascript.rb).
const std = @import("std");
const l = @import("../lexer.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rfn = l.rfn;
const rg = l.rg;
const rgn = l.rgn;
const rc = l.rc;
const rfc = l.rfc;

pub const keywords = [_][]const u8{ "async", "await", "break", "case", "catch", "continue", "debugger", "default", "delete", "do", "else", "export", "finally", "from", "for", "if", "import", "in", "instanceof", "new", "of", "return", "super", "switch", "this", "throw", "try", "typeof", "void", "while", "yield" };
const declarations = [_][]const u8{ "var", "let", "const", "with", "function", "class", "extends", "constructor", "get", "set", "static" };
const reserved = [_][]const u8{ "enum", "implements", "interface", "package", "private", "protected", "public" };
const constants = [_][]const u8{ "true", "false", "null", "NaN", "Infinity", "undefined" };
const builtins = [_][]const u8{ "Array", "Boolean", "Date", "Error", "Function", "Math", "netscape", "Number", "Object", "Packages", "RegExp", "String", "sun", "decodeURI", "decodeURIComponent", "encodeURI", "encodeURIComponent", "Error", "eval", "isFinite", "isNaN", "parseFloat", "parseInt", "document", "window", "navigator", "self", "global", "Promise", "Set", "Map", "WeakSet", "WeakMap", "Symbol", "Proxy", "Reflect", "Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array", "Uint16ClampedArray", "Int32Array", "Uint32Array", "Uint32ClampedArray", "Float32Array", "Float64Array", "DataView", "ArrayBuffer" };

pub const id = "(?i-mx:[\\p{L}\\p{Nl}$_][\\p{Word}]*)";

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |w| if (std.mem.eql(u8, w, name)) return true;
    return false;
}

fn toRegex(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.str_regex, m.text());
    lx.goto("regex");
}
fn toObject(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    lx.goto("object");
}
fn regexEnd(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.str_regex, m.text());
    lx.goto("regex_end");
}
fn popOnly(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    lx.pop(1);
}
fn groupError(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.err, m.text());
    lx.pop(2);
}
fn template(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.str_double, m.text());
    try lx.push("template_string");
}
fn ternary(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    try lx.push("ternary");
    try lx.push("expr_start");
}
fn decorator(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .punctuation, .name_decorator });
    try lx.push("expr_start");
}
fn call(lx: *l.Lex, m: l.Match) !void {
    try lx.token(if (contains(&keywords, m.group(1).?)) .keyword else .name_function, m.text());
}
fn ident(lx: *l.Lex, m: l.Match) !void {
    const t = m.text();
    if (contains(&keywords, t)) {
        try lx.token(.keyword, t);
        try lx.push("expr_start");
    } else if (contains(&declarations, t)) {
        try lx.token(.keyword_declaration, t);
        try lx.push("expr_start");
    } else if (contains(&reserved, t)) {
        try lx.token(.keyword_reserved, t);
    } else if (contains(&constants, t)) {
        try lx.token(.keyword_constant, t);
    } else if (contains(&builtins, t)) {
        try lx.token(.name_builtin, t);
    } else try lx.token(.name_other, t);
}
fn caseKw(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.keyword, m.text());
    lx.goto("expr_start");
}
fn objectOpen(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    try lx.pushSelf();
}
fn objectClose(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    lx.goto("statement");
}
fn objectKey(lx: *l.Lex, m: l.Match) !void {
    try lx.groups(m, &.{ .name_attribute, .text, .punctuation });
    try lx.push("expr_start");
}
fn ternaryColon(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.punctuation, m.text());
    lx.goto("expr_start");
}

pub const def = l.Def{
    .tag = "javascript",
    .aliases = &.{"js"},
    .states = &.{
        .{ .name = "multiline_comment", .rules = &.{
            rp("[*]/", .comment_multiline),
            r("[^*/]+", .comment_multiline),
            r("[*/]", .comment_multiline),
        } },
        .{ .name = "comments_and_whitespace", .rules = &.{
            r("\\s+", .text),
            r("<!--", .comment),
            r("//.*?$", .comment_single),
            rn("/[*]", .comment_multiline, "multiline_comment"),
        } },
        .{ .name = "expr_start", .rules = &.{
            l.mixin("comments_and_whitespace"),
            rc("/", toRegex),
            rc("[{]", toObject),
            rp("", .text),
        } },
        .{ .name = "regex", .rules = &.{
            rc("/", regexEnd),
            rp("[^/]\\n", .err),
            rp("\\n", .err),
            rn("\\[\\^", .str_escape, "regex_group"),
            rn("\\[", .str_escape, "regex_group"),
            r("\\\\.", .str_escape),
            r("[(][?][:=<!]", .str_escape),
            r("[{][\\d,]+[}]", .str_escape),
            r("[()?]", .str_escape),
            r(".", .str_regex),
        } },
        .{ .name = "regex_end", .rules = &.{
            rp("[gimuy]+", .str_regex),
            rc("", popOnly),
        } },
        .{ .name = "regex_group", .rules = &.{
            r("/", .str_escape),
            rc("[^/]\\n", groupError),
            rp("\\]", .str_escape),
            r("\\\\.", .str_escape),
            r(".", .str_regex),
        } },
        .{ .name = "bad_regex", .rules = &.{
            rp("[^\\n]+", .err),
        } },
        .{ .name = "root", .rules = &.{
            rfn("\\A\\s*#!.*?\\n", l.m_, .comment_preproc, "statement"),
            rn("(?<=\\n)(?=\\s|/|<!--)", .text, "expr_start"),
            l.mixin("comments_and_whitespace"),
            rfn(
                \\\+\+ | -- | ~ | \?\?=? | && | \|\| | \\(?=\n) | << | >>>? | ===
                \\               | !== 
            , l.x_, .operator, "expr_start"),
            rn("[-<>+*%&|\\^/!=]=?", .operator, "expr_start"),
            rn("[(\\[,]", .punctuation, "expr_start"),
            rn(";", .punctuation, "statement"),
            r("[)\\].]", .punctuation),
            rc("`", template),
            r("[?][.]", .punctuation),
            rc("[?]", ternary),
            rc("(\\@)(\\w+)?", decorator),
            rgn("(class)((?:\\s|\\\\\\s)+)", &.{ .keyword_declaration, .text }, "classname"),
            rf("([\\p{Nl}$_]*\\p{Lu}[\\p{Word}]*)[ \\t]*(?=(\\(.*\\)))", l.m_, .name_class),
            rg("(function)((?:\\s|\\\\\\s)+)(" ++ id ++ ")", &.{ .keyword_declaration, .text, .name_function }),
            r("function(?=(\\(.*\\)))", .keyword_declaration),
            rfc("(#?" ++ id ++ ")[ \\t]*(?=(\\(.*\\)))", l.m_, call),
            rn("[{}]", .punctuation, "statement"),
            rc("#?" ++ id, ident),
            r("[0-9][0-9]*\\.[0-9]+([eE][0-9]+)?[fd]?", .num_float),
            rf("0x[0-9a-fA-F]+", l.i_, .num_hex),
            rf("0o[0-7][0-7_]*", l.i_, .num_oct),
            rf("0b[01][01_]*", l.i_, .num_bin),
            r("[0-9]+", .num_integer),
            rn("\"", .str_delimiter, "dq"),
            rn("'", .str_delimiter, "sq"),
            r(":", .punctuation),
        } },
        .{ .name = "dq", .rules = &.{
            r("\\\\[\\\\nrt\"]?", .str_escape),
            r("[^\\\\\"]+", .str_double),
            rp("\"", .str_delimiter),
        } },
        .{ .name = "sq", .rules = &.{
            r("\\\\[\\\\nrt']?", .str_escape),
            r("[^\\\\']+", .str_single),
            rp("'", .str_delimiter),
        } },
        .{ .name = "classname", .rules = &.{
            rg("(" ++ id ++ ")((?:\\s|\\\\\\s)+)(extends)((?:\\s|\\\\\\s)+)", &.{ .name_class, .text, .keyword_declaration, .text }),
            rp(id, .name_class),
        } },
        .{ .name = "statement", .rules = &.{
            rc("case\\b", caseKw),
            rg("(" ++ id ++ ")(\\s*)(:)", &.{ .name_label, .text, .punctuation }),
            l.mixin("expr_start"),
        } },
        .{ .name = "object", .rules = &.{
            l.mixin("comments_and_whitespace"),
            rc("[{]", objectOpen),
            rc("[}]", objectClose),
            rc("(" ++ id ++ ")(\\s*)(:)", objectKey),
            r(":", .punctuation),
            l.mixin("root"),
        } },
        .{ .name = "ternary", .rules = &.{
            rc(":", ternaryColon),
            l.mixin("root"),
        } },
        .{ .name = "template_string", .rules = &.{
            rn("[$]{", .punctuation, "template_string_expr"),
            rp("`", .str_double),
            r("\\\\[$`\\\\]", .str_escape),
            r("[^$`\\\\]+", .str_double),
            r("[\\\\$]", .str_double),
        } },
        .{ .name = "template_string_expr", .rules = &.{
            rp("}", .punctuation),
            l.mixin("root"),
        } },
    },
};
