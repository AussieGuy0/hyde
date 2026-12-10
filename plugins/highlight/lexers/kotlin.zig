//! Rouge's Kotlin lexer (rouge/lexers/kotlin.rb).
const l = @import("../lexer.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rg = l.rg;
const rgn = l.rgn;

const keywords = l.alt(&.{ "abstract", "annotation", "as", "break", "by", "catch", "class", "companion", "const", "constructor", "continue", "crossinline", "do", "dynamic", "else", "enum", "external", "false", "final", "finally", "for", "fun", "get", "if", "import", "in", "infix", "inline", "inner", "interface", "internal", "is", "lateinit", "noinline", "null", "object", "open", "operator", "out", "override", "package", "private", "protected", "public", "reified", "return", "sealed", "set", "super", "suspend", "tailrec", "this", "throw", "true", "try", "typealias", "typeof", "val", "var", "vararg", "when", "where", "while", "yield" });

const name_chars = "(?-mix:[-\\p{Lu}\\p{Ll}\\p{Lt}\\p{Lm}\\p{Nl}\\p{Nd}\\p{Pc}\\p{Cf}\\p{Mn}\\p{Mc}]*)";
const class_name = "(?-mix:`?[\\p{Lu}]" ++ name_chars ++ "`?)";
const name = "(?-mix:`?[_\\p{Lu}\\p{Ll}\\p{Lt}\\p{Lm}\\p{Nl}]" ++ name_chars ++ "`?)";

const dec_digits = "(?-mix:([0-9][0-9_]*[0-9])|[0-9])";
const exponent = "(?-mix:[eE][+-]?(" ++ dec_digits ++ "))";
const double = "(?-mix:((" ++ dec_digits ++ ")?\\." ++ dec_digits ++ "(" ++ exponent ++ ")?)|(" ++ dec_digits ++ exponent ++ "))";

pub const def = l.Def{
    .tag = "kotlin",
    .states = &.{
        .{ .name = "root", .rules = &.{
            rg("\\b(companion)(\\s+)(object)\\b", &.{ .keyword, .text, .keyword }),
            rgn("\\b(class|data\\s+class|interface|object)(\\s+)", &.{ .keyword_declaration, .text }, "class"),
            rgn("\\b(fun)(\\s+)", &.{ .keyword, .text }, "function"),
            rgn("\\b(package|import)(\\s+)", &.{ .keyword, .text }, "package"),
            rgn("\\b(val|var)(\\s+)(\\()", &.{ .keyword_declaration, .text, .punctuation }, "destructure"),
            rgn("\\b(val|var)(\\s+)", &.{ .keyword_declaration, .text }, "property"),
            rg("(return|continue|break|this|super)(@" ++ name ++ ")?\\b", &.{ .keyword, .name_decorator }),
            r("\\bfun\\b", .keyword),
            r("\\b(?:" ++ keywords ++ ")\\b", .keyword),
            r("^\\s*\\[.*?\\]", .name_attribute),
            r("[^\\S\\n]+", .text),
            r("\\\\\\n", .text),
            r("//.*?$", .comment_single),
            r("/[*].*[*]/", .comment_multiline),
            rn("/[*].*", .comment_multiline, "comment"),
            r("\\n", .text),
            rg("(::)(class)", &.{ .operator, .keyword }),
            r("::|!!|\\?[:.]", .operator),
            r("(\\.\\.)", .operator),
            r("(" ++ double ++ "[fF]?)|(" ++ dec_digits ++ "[fF])", .num_float),
            r("0[bB]([01][01_]*[01]|[01])[uU]?L?", .num_bin),
            r("0[xX]([0-9a-fA-F][0-9a-fA-F_]*[0-9a-fA-F]|[0-9a-fA-F])[uU]?L?", .num_hex),
            r("(([1-9][0-9_]*[0-9])|[0-9])[uU]?L?", .num_integer),
            r("[~!%^&*()+=|\\[\\]:;,.<>/?-]", .punctuation),
            r("[{}]", .punctuation),
            rf("@\"(\"\"|[^\"])*\"", l.m_, .str),
            rf("\"\"\".*?\"\"\"", l.m_, .str),
            rf("\"(\\\\\\\\|\\\\\"|[^\"\\n])*[\"\\n]", l.m_, .str),
            r("'\\\\.'|'[^\\\\]'", .str_char),
            r("(@" ++ class_name ++ ")", .name_decorator),
            rgn("(" ++ class_name ++ ")(<)", &.{ .name_class, .punctuation }, "generic_parameters"),
            r(class_name, .name_class),
            r("(" ++ name ++ ")(?=\\s*[({])", .name_function),
            r("(" ++ name ++ ")@", .name_decorator),
            r(name, .name),
        } },
        .{ .name = "package", .rules = &.{
            rp("\\S+", .name_namespace),
        } },
        .{ .name = "class", .rules = &.{
            rp(class_name, .name_class),
        } },
        .{ .name = "function", .rules = &.{
            rn("(<)", .punctuation, "generic_parameters"),
            r("(\\s+)", .text),
            rg("(" ++ class_name ++ ")(\\.)", &.{ .name_class, .punctuation }),
            rp(name, .name_function),
        } },
        .{ .name = "generic_parameters", .rules = &.{
            r(class_name, .name_class),
            rn("(<)", .punctuation, "generic_parameters"),
            r("(reified|out|in)", .keyword),
            r("([,:.?])", .punctuation),
            r("(\\s+)", .text),
            rp("(>)", .punctuation),
        } },
        .{ .name = "property", .rules = &.{
            rn("(<)", .punctuation, "generic_parameters"),
            r("(\\s+)", .text),
            rp(name, .name_property),
        } },
        .{ .name = "destructure", .rules = &.{
            r("(,)", .punctuation),
            rp("(\\))", .punctuation),
            r("(\\s+)", .text),
            r(name, .name_property),
        } },
        .{ .name = "comment", .rules = &.{
            rn("/[*]", .comment_multiline, "comment"),
            rp("[*]/", .comment_multiline),
            r("[^/*]+", .comment_multiline),
            r("[/*]", .comment_multiline),
        } },
    },
};
