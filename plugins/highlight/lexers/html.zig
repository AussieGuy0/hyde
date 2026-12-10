//! Rouge's HTML lexer (rouge/lexers/html.rb).
const l = @import("../lexer.zig");
const javascript = @import("javascript.zig");
const css = @import("css.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rfn = l.rfn;
const rfp = l.rfp;
const rc = l.rc;
const rfc = l.rfc;

const Vars = struct {
    javascript: ?*l.Lex = null,
    css: ?*l.Lex = null,
};

fn start(lx: *l.Lex) !void {
    const v = try lx.varsAs(Vars);
    v.javascript = try l.Lex.init(lx.a, lx.engine, &javascript.def, lx.out);
    v.css = try l.Lex.init(lx.a, lx.engine, &css.def, lx.out);
}

fn script(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.name_tag, m.text());
    try (try lx.varsAs(Vars)).javascript.?.reset();
    try lx.push("script_content");
    try lx.push("tag");
}
fn style(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.name_tag, m.text());
    try (try lx.varsAs(Vars)).css.?.reset();
    try lx.push("style_content");
    try lx.push("tag");
}
fn tagName(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.name_tag, m.text());
    lx.goto("tag_end_end");
}
fn startName(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.name_tag, m.text());
    lx.goto("tag");
}
fn toTag(lx: *l.Lex, m: l.Match) !void {
    _ = m;
    lx.goto("tag");
}
fn toDq(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.str, m.text());
    lx.goto("dq");
}
fn toSq(lx: *l.Lex, m: l.Match) !void {
    try lx.token(.str, m.text());
    lx.goto("sq");
}
fn scriptText(lx: *l.Lex, m: l.Match) !void {
    try lx.delegateTo((try lx.varsAs(Vars)).javascript.?, m.text());
}
fn styleText(lx: *l.Lex, m: l.Match) !void {
    try lx.delegateTo((try lx.varsAs(Vars)).css.?, m.text());
}

const name = "[\\p{L}:_-][\\p{Word}\\p{Cf}:.·-]*";

pub const def = l.Def{
    .tag = "html",
    .start = start,
    .states = &.{
        .{ .name = "root", .rules = &.{
            rf("[^<&]+", l.m_, .text),
            r("&\\S*?;", .name_entity),
            rf("<!DOCTYPE .*?>", l.im_, .comment_preproc),
            rf("<!\\[CDATA\\[.*?\\]\\]>", l.m_, .comment_preproc),
            rn("<!--", .comment, "comment"),
            rf("<\\?.*?\\?>", l.m_, .comment_preproc),
            rfc("<\\s*script\\s*", l.m_, script),
            rfc("<\\s*style\\s*", l.m_, style),
            rn("</", .name_tag, "tag_end"),
            rn("<", .name_tag, "tag_start"),
            rn("<\\s*" ++ name, .name_tag, "tag"),
            r("<\\s*/\\s*" ++ name ++ "\\s*>", .name_tag),
        } },
        .{ .name = "tag_end", .rules = &.{
            l.mixin("tag_end_end"),
            rc(name, tagName),
        } },
        .{ .name = "tag_end_end", .rules = &.{
            r("\\s+", .text),
            rp(">", .name_tag),
        } },
        .{ .name = "tag_start", .rules = &.{
            r("\\s+", .text),
            rc(name, startName),
            rc("", toTag),
        } },
        .{ .name = "comment", .rules = &.{
            r("[^-]+", .comment),
            rp("-->", .comment),
            r("-", .comment),
        } },
        .{ .name = "tag", .rules = &.{
            rf("\\s+", l.m_, .text),
            rfn("[\\p{L}:_\\[\\]()*.-][\\p{Word}\\p{Cf}:.·\\[\\]()*-]*\\s*=\\s*", l.m_, .name_attribute, "attr"),
            r("[\\p{L}:_*#-][\\p{Word}\\p{Cf}:.·*#-]*", .name_attribute),
            rfp("/?\\s*>", l.m_, .name_tag),
        } },
        .{ .name = "attr", .rules = &.{
            rc("\"", toDq),
            rc("'", toSq),
            rp("[^\\s>]+", .str),
        } },
        .{ .name = "dq", .rules = &.{
            rp("\"", .str),
            r("[^\"]+", .str),
        } },
        .{ .name = "sq", .rules = &.{
            rp("'", .str),
            r("[^']+", .str),
        } },
        .{ .name = "script_content", .rules = &.{
            rc("[^<]+", scriptText),
            rfp("<\\s*/\\s*script\\s*>", l.m_, .name_tag),
            rc("<", scriptText),
        } },
        .{ .name = "style_content", .rules = &.{
            rc("[^<]+", styleText),
            rfp("<\\s*/\\s*style\\s*>", l.m_, .name_tag),
            rc("<", styleText),
        } },
    },
};
