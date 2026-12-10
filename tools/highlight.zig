//! Prints the highlighter's HTML for a file: hyde-highlight LANG FILE
const std = @import("std");
const highlight = @import("plugins").highlight;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) {
        std.debug.print("usage: hyde-highlight LANG FILE\n", .{});
        std.process.exit(2);
    }
    const code = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], a, .limited(64 << 20));
    var engine = highlight.lexer.Engine{ .a = a };
    const html = (try highlight.highlight(a, &engine, args[1], code)) orelse {
        std.debug.print("no lexer for {s}\n", .{args[1]});
        std.process.exit(1);
    };
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &buf);
    try w.interface.writeAll(html);
    try w.interface.flush();
}
