//! Rouge's XML lexer (rouge/lexers/xml.rb).
const l = @import("../lexer.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rfn = l.rfn;
const rfp = l.rfp;

pub const def = l.Def{
    .tag = "xml",
    .states = &.{
        .{ .name = "root", .rules = &.{
            r("[^<&]+", .text),
            r("&\\S*?;", .name_entity),
            r("<!\\[CDATA\\[.*?\\]\\]\\>", .comment_preproc),
            rn("<!--", .comment, "comment"),
            r("<\\?.*?\\?>", .comment_preproc),
            r("<![^>]*>", .comment_preproc),
            rfn("<\\s*[\\p{L}:_][\\p{Word}\\p{Cf}:.·-]*", l.m_, .name_tag, "tag"),
            rf("<\\s*/\\s*[\\p{L}:_][\\p{Word}\\p{Cf}:.·-]*\\s*>", l.m_, .name_tag),
        } },
        .{ .name = "comment", .rules = &.{
            rf("[^-]+", l.m_, .comment),
            rp("-->", .comment),
            r("-", .comment),
        } },
        .{ .name = "tag", .rules = &.{
            rf("\\s+", l.m_, .text),
            rfn("[\\p{L}:_][\\p{Word}\\p{Cf}:.·-]*\\s*=", l.m_, .name_attribute, "attr"),
            rp("/?\\s*>", .name_tag),
        } },
        .{ .name = "attr", .rules = &.{
            rf("\\s+", l.m_, .text),
            rfp("\".*?\"|'.*?'|[^\\s>]+", l.m_, .str),
        } },
    },
};
