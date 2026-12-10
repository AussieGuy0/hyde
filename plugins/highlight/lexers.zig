//! The lexers, by Rouge tag and alias.
const std = @import("std");
const lexer = @import("lexer.zig");

const all = [_]*const lexer.Def{
    &@import("lexers/plaintext.zig").def,
    &@import("lexers/java.zig").def,
    &@import("lexers/kotlin.zig").def,
    &@import("lexers/xml.zig").def,
    &@import("lexers/ini.zig").def,
    &@import("lexers/yaml.zig").def,
    &@import("lexers/shell.zig").def,
    &@import("lexers/clojure.zig").def,
    &@import("lexers/javascript.zig").def,
    &@import("lexers/css.zig").def,
    &@import("lexers/html.zig").def,
    &@import("lexers/ruby.zig").def,
};

pub fn find(name: []const u8) ?*const lexer.Def {
    for (all) |d| {
        if (std.mem.eql(u8, d.tag, name)) return d;
        for (d.aliases) |al| if (std.mem.eql(u8, al, name)) return d;
    }
    return null;
}
