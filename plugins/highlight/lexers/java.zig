//! Rouge's Java lexer (rouge/lexers/java.rb).
const l = @import("../lexer.zig");
const r = l.r;
const rf = l.rf;
const rn = l.rn;
const rp = l.rp;
const rfp = l.rfp;
const rg = l.rg;
const rfc = l.rfc;

const keywords = l.alt(&.{ "assert", "break", "case", "catch", "continue", "default", "do", "else", "finally", "for", "if", "goto", "instanceof", "new", "return", "switch", "this", "throw", "try", "while" });
const declarations = l.alt(&.{ "abstract", "const", "enum", "extends", "final", "implements", "native", "private", "protected", "public", "static", "strictfp", "super", "synchronized", "throws", "transient", "volatile" });
const types = l.alt(&.{ "boolean", "byte", "char", "double", "float", "int", "long", "short", "var", "void" });

const id = "(?-mix:[[:alpha:]_][[:word:]]*)";
const const_name = "[[:upper:]][[:upper:][:digit:]_]*\\b";
const class_name = "[[:upper:]][[:alnum:]]*\\b";
const digit = "(?-mix:[0-9]_+[0-9]|[0-9])";
const bin_digit = "(?-mix:[01]_+[01]|[01])";
const oct_digit = "(?-mix:[0-7]_+[0-7]|[0-7])";
const hex_digit = "(?i-mx:[0-9a-f]_+[0-9a-f]|[0-9a-f])";

fn method(lx: *l.Lex, m: l.Match) !void {
    try lx.delegate(&def, m.group(1));
    try lx.token(.name_function, m.group(2));
    try lx.token(.text, m.group(3));
    try lx.token(.operator, m.group(4));
}

pub const def = l.Def{
    .tag = "java",
    .states = &.{
        .{ .name = "root", .rules = &.{
            r("[^\\S\\n]+", .text),
            r("//.*?$", .comment_single),
            rf("/\\*.*?\\*/", l.m_, .comment_multiline),
            r("(?:" ++ keywords ++ ")\\b", .keyword),
            rfc(
                \\
                \\          (\s*(?:[a-zA-Z_][a-zA-Z0-9_.\[\]<>]*\s+)+?) # return arguments
                \\          ([a-zA-Z_][a-zA-Z0-9_]*)                  # method name
                \\          (\s*)(\()                                 # signature start
                \\        
            , l.mx_, method),
            r("@" ++ id, .name_decorator),
            r("(?:" ++ declarations ++ ")\\b", .keyword_declaration),
            r("(?:" ++ types ++ ")\\b", .keyword_type),
            r("(?:true|false|null)\\b", .keyword_constant),
            rn("(?:class|interface|record)\\b", .keyword_declaration, "class"),
            rn("(?:import|package)\\b", .keyword_namespace, "import"),
            rf("\"\"\"\\s*\\n.*?(?<!\\\\)\"\"\"", l.m_, .str_heredoc),
            r("\"(\\\\\\\\|\\\\\"|[^\"])*\"", .str),
            r("'(?:\\\\.|[^\\\\]|\\\\u[0-9a-f]{4})'", .str_char),
            rg("(\\.)(" ++ id ++ ")", &.{ .operator, .name_attribute }),
            r(id ++ ":", .name_label),
            r(const_name, .name_constant),
            r(class_name, .name_class),
            r("\\$?" ++ id, .name),
            r("[~^*!%&\\[\\](){}<>\\|+=:;,.\\/?-]", .operator),
            r(digit ++ "+\\." ++ digit ++ "+([eE]" ++ digit ++ "+)?[fd]?", .num_float),
            rf("0b" ++ bin_digit ++ "+", l.i_, .num_bin),
            rf("0x" ++ hex_digit ++ "+", l.i_, .num_hex),
            r("0" ++ oct_digit ++ "+", .num_oct),
            r(digit ++ "+L?", .num_integer),
            r("\\n", .text),
        } },
        .{ .name = "class", .rules = &.{
            rf("\\s+", l.m_, .text),
            rp(id, .name_class),
        } },
        .{ .name = "import", .rules = &.{
            rf("\\s+", l.m_, .text),
            rfp("[a-z0-9_.]+\\*?", l.i_, .name_namespace),
        } },
    },
};
