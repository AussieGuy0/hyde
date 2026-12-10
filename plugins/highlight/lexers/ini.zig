//! Rouge's INI lexer (rouge/lexers/ini.rb).
const l = @import("../lexer.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rgn = l.rgn;

const identifier = "(?-mix:[\\w\\-.]+)";

pub const def = l.Def{
    .tag = "ini",
    .states = &.{
        .{ .name = "basic", .rules = &.{
            r("\\s+", .text_whitespace),
            r("[;#].*?\\n", .comment),
            r("\\\\\\n", .str_escape),
        } },
        .{ .name = "root", .rules = &.{
            l.mixin("basic"),
            rgn("(" ++ identifier ++ ")(\\s*)(=)", &.{ .name_property, .text_whitespace, .punctuation }, "value"),
            r("\\[.*?\\]", .name_namespace),
            r("(.+?)", .name_attribute),
        } },
        .{ .name = "value", .rules = &.{
            rp("\\n", .text),
            l.mixin("basic"),
            rn("\"", .str, "dq"),
            r("'.*?'", .str),
            l.mixin("esc_str"),
            r("[^\\\\\\n]+", .str),
        } },
        .{ .name = "dq", .rules = &.{
            rp("\"", .str),
            l.mixin("esc_str"),
            rf("[^\\\\\"]+", l.m_, .str),
        } },
        .{ .name = "esc_str", .rules = &.{
            rf("\\\\.", l.m_, .str_escape),
        } },
    },
};
