//! The end-to-end test: builds a site and compares the output with the files
//! it should produce, byte for byte.
//!
//!   hyde-fixture SOURCE EXPECTED OUT    build into OUT and compare with EXPECTED
//!   hyde-fixture SOURCE EXPECTED        build into EXPECTED, to update it
//!
//! `zig build test` runs the first form on test/fixture, and
//! `zig build update-fixture` the second. The build time is fixed, so the
//! output doesn't change from run to run. Broken internal links fail the
//! build, as in `hyde check`.
const std = @import("std");
const hyde = @import("hyde");
const plugins = @import("plugins");

/// 2025-01-01 00:00:00 UTC.
const time = 1735689600;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3 and args.len != 4) {
        std.debug.print("usage: hyde-fixture SOURCE EXPECTED [OUT]\n", .{});
        std.process.exit(2);
    }
    const updating = args.len == 3;
    const out = if (updating) args[2] else args[3];

    const site = try hyde.Site.init(a, io, &plugins.all, .{
        .source = args[1],
        .destination = out,
        .time = time,
    });
    site.read() catch |err| return exitWith(err);
    site.render() catch |err| return exitWith(err);
    const broken = hyde.links.report(site, try hyde.links.check(site));
    if (broken > 0) {
        std.debug.print("{d} broken link(s) in {s}\n", .{ broken, args[1] });
        std.process.exit(1);
    }
    site.write() catch |err| return exitWith(err);
    if (updating) {
        std.debug.print("Updated {s}\n", .{out});
        return;
    }

    const expected = try listFiles(a, io, args[2]);
    const actual = try listFiles(a, io, out);
    var failures: usize = 0;
    for (expected) |rel| {
        if (!contains(actual, rel)) {
            std.debug.print("missing: {s}\n", .{rel});
            failures += 1;
            continue;
        }
        const want = try readFile(a, io, args[2], rel);
        const got = try readFile(a, io, out, rel);
        if (!std.mem.eql(u8, want, got)) {
            failures += 1;
            reportDifference(rel, want, got);
        }
    }
    for (actual) |rel| if (!contains(expected, rel)) {
        std.debug.print("unexpected: {s}\n", .{rel});
        failures += 1;
    };
    if (failures > 0) {
        std.debug.print(
            \\{d} file(s) differ from {s}.
            \\If the change is intended, run `zig build update-fixture` and
            \\review the diff (see test/fixture/README.md).
            \\
        , .{ failures, args[2] });
        std.process.exit(1);
    }
}

fn exitWith(err: anyerror) !void {
    if (err == error.BuildFailed) std.process.exit(1);
    return err;
}

/// Every file under `root`, as sorted paths relative to it.
fn listFiles(a: std.mem.Allocator, io: std.Io, root: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var files = std.ArrayList([]const u8).empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .directory) try files.append(a, try a.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, files.items, {}, lessThan);
    return files.items;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

fn readFile(a: std.mem.Allocator, io: std.Io, root: []const u8, rel: []const u8) ![]const u8 {
    const path = try std.fs.path.join(a, &.{ root, rel });
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20));
}

/// Print the first line that differs, with its number.
fn reportDifference(rel: []const u8, want: []const u8, got: []const u8) void {
    var w = std.mem.splitScalar(u8, want, '\n');
    var g = std.mem.splitScalar(u8, got, '\n');
    var line: usize = 1;
    while (true) : (line += 1) {
        const x = w.next();
        const y = g.next();
        if (x == null and y == null) break;
        if (x != null and y != null and std.mem.eql(u8, x.?, y.?)) continue;
        std.debug.print("differs: {s}:{d}\n  expected: {s}\n  actual:   {s}\n", .{ rel, line, x orelse "(end of file)", y orelse "(end of file)" });
        return;
    }
    std.debug.print("differs: {s}\n", .{rel});
}
