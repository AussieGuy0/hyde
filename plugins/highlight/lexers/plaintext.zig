//! Rouge's PlainText lexer: the whole input as one text token.
const l = @import("../lexer.zig");

fn stream(lx: *l.Lex, input: []const u8) !void {
    try lx.token(.text, input);
}

pub const def = l.Def{
    .tag = "plaintext",
    .aliases = &.{"text"},
    .states = &.{.{ .name = "root", .rules = &.{} }},
    .stream = stream,
};
