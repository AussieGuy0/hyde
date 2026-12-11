const std = @import("std");
const hyde = @import("hyde");
const plugins = @import("plugins");
const serve = @import("serve.zig");

const usage =
    \\Usage: hyde build [options]
    \\       hyde serve [options]
    \\       hyde check [options]
    \\
    \\Builds a Jekyll-compatible site, warning about broken internal links.
    \\`serve` also serves it over HTTP and rebuilds it when the source
    \\changes; in development it sets `site.url` to the server's address, as
    \\`jekyll serve` does. `check` renders the site without writing it and
    \\fails if any internal link or #anchor leads nowhere.
    \\
    \\Options:
    \\  -s, --source DIR         Source directory (default: .)
    \\  -d, --destination DIR    Destination directory (default: <source>/_site)
    \\      --config FILE[,FILE] Config files (default: _config.yml)
    \\      --time SECONDS       Build time as a Unix timestamp (default: now,
    \\                           or $SOURCE_DATE_EPOCH)
    \\  -V, --verbose            Print each file as it is rendered and written
    \\                           (and, when serving, each request)
    \\  -h, --help               Show this help
    \\
    \\Serve options:
    \\  -H, --host HOST          Address to listen on (default: 127.0.0.1)
    \\  -P, --port PORT          Port to listen on (default: 4000)
    \\  -l, --livereload         Reload open pages after each rebuild
    \\      --no-watch           Don't rebuild when files change
    \\
;

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = init.io;

    var args = init.minimal.args.iterate();
    defer args.deinit();
    _ = args.skip();

    var options: hyde.Options = .{};
    var serve_options: serve.Options = .{};
    var serve_flag: ?[]const u8 = null;
    var command: ?[]const u8 = null;
    var config_files = std.ArrayList([]const u8).empty;
    while (args.next()) |arg| {
        const eql = std.mem.eql;
        if (eql(u8, arg, "-h") or eql(u8, arg, "--help")) {
            try std.Io.File.stdout().writeStreamingAll(io, usage);
            return;
        } else if (eql(u8, arg, "-s") or eql(u8, arg, "--source")) {
            options.source = try arena.dupe(u8, args.next() orelse return fail(io, "--source needs a directory"));
        } else if (eql(u8, arg, "-d") or eql(u8, arg, "--destination")) {
            options.destination = try arena.dupe(u8, args.next() orelse return fail(io, "--destination needs a directory"));
        } else if (eql(u8, arg, "--config")) {
            const list = args.next() orelse return fail(io, "--config needs a file");
            var it = std.mem.splitScalar(u8, list, ',');
            while (it.next()) |f| try config_files.append(arena, try arena.dupe(u8, f));
        } else if (eql(u8, arg, "--time")) {
            const t = args.next() orelse return fail(io, "--time needs a timestamp");
            options.time = std.fmt.parseInt(i64, t, 10) catch return fail(io, "--time needs a Unix timestamp");
        } else if (eql(u8, arg, "-V") or eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (eql(u8, arg, "-H") or eql(u8, arg, "--host")) {
            serve_flag = "--host";
            serve_options.host = try arena.dupe(u8, args.next() orelse return fail(io, "--host needs an address"));
        } else if (eql(u8, arg, "-P") or eql(u8, arg, "--port")) {
            serve_flag = "--port";
            const p = args.next() orelse return fail(io, "--port needs a number");
            serve_options.port = std.fmt.parseInt(u16, p, 10) catch return fail(io, "--port needs a number from 0 to 65535");
        } else if (eql(u8, arg, "-l") or eql(u8, arg, "--livereload")) {
            serve_flag = "--livereload";
            serve_options.livereload = true;
        } else if (eql(u8, arg, "--no-watch")) {
            serve_flag = "--no-watch";
            serve_options.watch = false;
        } else if (command == null and arg.len > 0 and arg[0] != '-') {
            command = try arena.dupe(u8, arg);
        } else {
            return fail(io, "unknown option; see hyde --help");
        }
    }
    const cmd = command orelse "build";
    const serving = std.mem.eql(u8, cmd, "serve") or std.mem.eql(u8, cmd, "s");
    const checking = std.mem.eql(u8, cmd, "check");
    if (!serving and !checking and !std.mem.eql(u8, cmd, "build") and !std.mem.eql(u8, cmd, "b")) return fail(io, "unknown command; see hyde --help");
    if (!serving) if (serve_flag) |f| return fail(io, try std.fmt.allocPrint(arena, "{s} is only for hyde serve", .{f}));
    options.config_files = config_files.items;
    if (init.environ_map.get("JEKYLL_ENV")) |e| options.environment = try arena.dupe(u8, e);
    if (options.time == null) {
        if (init.environ_map.get("SOURCE_DATE_EPOCH")) |s| options.time = std.fmt.parseInt(i64, s, 10) catch null;
    }

    if (serving) {
        if (std.mem.eql(u8, options.environment, "development")) options.url = try serve.defaultUrl(arena, serve_options);
        serve.run(std.heap.smp_allocator, io, &plugins.all, options, serve_options) catch |err| return exitWith(err);
        return;
    }

    const site = hyde.Site.init(arena, io, &plugins.all, options) catch |err| return exitWith(err);
    if (checking) {
        site.read() catch |err| return exitWith(err);
        site.render() catch |err| return exitWith(err);
        const n = hyde.links.report(site, hyde.links.check(site) catch |err| return exitWith(err));
        if (n > 0) {
            std.debug.print("{d} broken link(s)\n", .{n});
            std.process.exit(1);
        }
        std.debug.print("No broken links\n", .{});
        return;
    }
    site.build() catch |err| return exitWith(err);
    std.debug.print("Built site into {s}\n", .{site.dest});
}

fn exitWith(err: anyerror) !void {
    if (err == error.BuildFailed) std.process.exit(1);
    return err;
}

fn fail(io: std.Io, msg: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io, "hyde: ");
    try std.Io.File.stderr().writeStreamingAll(io, msg);
    try std.Io.File.stderr().writeStreamingAll(io, "\n");
    std.process.exit(1);
}

test {
    _ = serve;
}
