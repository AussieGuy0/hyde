//! `hyde serve`: build the site, serve the destination over HTTP, and rebuild
//! when the source changes.
//!
//! Like `jekyll serve`, it sets `site.url` to the server's address in the
//! development environment, serves the site under its `baseurl`, maps
//! `/about` to `about.html` and answers missing pages with `404.html`. With
//! live reload on, HTML responses get a small script that reloads the page
//! after each rebuild (over server-sent events; nothing is written to disk).
const std = @import("std");
const hyde = @import("hyde");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = std.http;

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 4000,
    watch: bool = true,
    livereload: bool = false,
};

const livereload_path = "/__hyde/livereload";

const State = struct {
    io: Io,
    gpa: Allocator,
    plugins: []const hyde.Plugin,
    site_options: hyde.Options,
    options: Options,
    /// Held exclusively while building, shared while serving output.
    lock: Io.RwLock = .init,
    /// The last successful build, and the arena holding it.
    arena: ?*std.heap.ArenaAllocator = null,
    site: *hyde.Site = undefined,
    baseurl: []const u8 = "",
    /// Bumped after each successful build, for live reload.
    generation: std.atomic.Value(u64) = .init(0),
    /// What the last successful build leaves for the next, incremental one.
    cache: ?*hyde.incremental.Cache = null,
};

/// The URL `jekyll serve` gives `site.url`.
pub fn defaultUrl(allocator: Allocator, options: Options) ![]const u8 {
    const host = if (std.mem.eql(u8, options.host, "127.0.0.1")) "localhost" else options.host;
    return std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ host, options.port });
}

/// Build, then serve until the process is stopped. Returns only if the first
/// build fails or the address can't be listened on.
pub fn run(gpa: Allocator, io: Io, plugins: []const hyde.Plugin, site_options: hyde.Options, options: Options) !void {
    var state: State = .{ .io = io, .gpa = gpa, .plugins = plugins, .site_options = site_options, .options = options };
    try build(&state);
    std.debug.print("Built site into {s}\n", .{state.site.dest});

    const address = parseHost(options.host, options.port) catch {
        std.debug.print("error: --host must be an IP address or localhost, not '{s}'\n", .{options.host});
        return error.BuildFailed;
    };
    // `reuse_address` lets a restart reuse the port at once, but on POSIX it
    // also lets two servers share it: refuse if something already answers.
    if (inUse(io, address)) {
        std.debug.print("error: something is already listening on {s}:{d}; try another --port\n", .{ options.host, options.port });
        return error.BuildFailed;
    }
    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        std.debug.print("error: could not listen on {s}:{d}: {s}\n", .{ options.host, options.port, @errorName(err) });
        return error.BuildFailed;
    };
    defer server.deinit(io);

    var group: Io.Group = .init;
    defer group.cancel(io);
    if (options.watch) {
        group.concurrent(io, watch, .{&state}) catch |err| std.debug.print("warning: not watching for changes: {s}\n", .{@errorName(err)});
    }
    std.debug.print("Server address: http://{s}:{d}{s}/\n", .{ options.host, options.port, state.baseurl });
    std.debug.print("Server running... press ctrl-c to stop.\n", .{});
    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => return,
            else => continue,
        };
        group.concurrent(io, handleConnection, .{ &state, stream }) catch stream.close(io);
    }
}

fn inUse(io: Io, address: Io.net.IpAddress) bool {
    var probe = address;
    // A wildcard address is reached through loopback.
    if (probe == .ip4 and std.mem.eql(u8, &probe.ip4.bytes, &.{ 0, 0, 0, 0 })) probe = .{ .ip4 = .loopback(address.getPort()) };
    if (probe == .ip6 and std.mem.eql(u8, &probe.ip6.bytes, &@as([16]u8, @splat(0)))) probe = .{ .ip6 = .loopback(address.getPort()) };
    // Local addresses answer or refuse at once, so no timeout is needed
    // (Zig 0.17 doesn't implement one for connect yet).
    const stream = probe.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

fn parseHost(host: []const u8, port: u16) !Io.net.IpAddress {
    if (std.mem.eql(u8, host, "localhost")) return Io.net.IpAddress.parse("127.0.0.1", port);
    return Io.net.IpAddress.parse(host, port);
}

// ------------------------------------------------------------------ building

fn build(state: *State) !void {
    const arena = try state.gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(std.heap.page_allocator);
    errdefer {
        arena.deinit();
        state.gpa.destroy(arena);
    }
    state.lock.lockUncancelable(state.io);
    defer state.lock.unlock(state.io);
    // After a failure the destination may be half written: build it all.
    errdefer if (state.cache) |c| {
        c.deinit(state.gpa);
        state.cache = null;
    };
    const site = try hyde.Site.init(arena.allocator(), state.io, state.plugins, state.site_options);
    site.cache = state.cache;
    try site.build();
    const cache = try hyde.incremental.Cache.fromSite(state.gpa, site);
    if (state.cache) |old| old.deinit(state.gpa);
    state.cache = cache;
    if (site.changes) |ch| {
        std.debug.print("Rendered {d} of {d} documents.\n", .{ ch.rendered, ch.rendered + ch.reused });
    } else if (site.cache != null) std.debug.print("Rendered everything (the configuration changed).\n", .{});
    if (state.arena) |old| {
        old.deinit();
        state.gpa.destroy(old);
    }
    state.arena = arena;
    state.site = site;
    state.baseurl = "";
    if (site.config.get("baseurl")) |b| if (b == .string) {
        state.baseurl = std.mem.trimEnd(u8, b.string, "/");
    };
    _ = state.generation.fetchAdd(1, .release);
}

// ------------------------------------------------------------------ watching

/// Each watched file's path, with its size and modification time.
const Snapshot = std.StringHashMapUnmanaged(u128);

fn watch(state: *State) Io.Cancelable!void {
    const io = state.io;
    var prev_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer prev_arena.deinit();
    var prev = scan(state, prev_arena.allocator()) catch Snapshot.empty;
    while (true) {
        try io.sleep(.fromMilliseconds(300), .awake);
        var next_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        var next = scan(state, next_arena.allocator()) catch {
            next_arena.deinit();
            continue;
        };
        if (countChanges(&prev, &next, null) == 0) {
            next_arena.deinit();
            continue;
        }
        // Editors often write a file in several steps: let them finish.
        try io.sleep(.fromMilliseconds(100), .awake);
        next_arena.deinit();
        next_arena = .init(std.heap.page_allocator);
        next = scan(state, next_arena.allocator()) catch Snapshot.empty;

        var changed: [5][]const u8 = undefined;
        const n = countChanges(&prev, &next, &changed);
        if (n > 0) {
            std.debug.print("Regenerating: {d} file(s) changed\n", .{n});
            for (changed[0..@min(n, changed.len)]) |p| std.debug.print("    {s}\n", .{p});
            if (n > changed.len) std.debug.print("    ...\n", .{});
        }
        // Removed files' names are in the old snapshot: free it only now.
        prev_arena.deinit();
        prev_arena = next_arena;
        prev = next;
        if (n == 0) continue;
        const start = Io.Timestamp.now(io, .awake);
        build(state) catch |err| {
            if (err != error.BuildFailed) std.debug.print("error: {s}\n", .{@errorName(err)});
            std.debug.print("Build failed; serving the last good build where it remains.\n", .{});
            continue;
        };
        const ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        const ums: u64 = @intCast(@max(ms, 0));
        std.debug.print("...done in {d}.{d:0>3} seconds.\n", .{ ums / 1000, ums % 1000 });
    }
}

/// Files added, removed or changed between two snapshots; the first few
/// paths go into `names`.
fn countChanges(old: *const Snapshot, new: *const Snapshot, names: ?*[5][]const u8) usize {
    var n: usize = 0;
    var it = new.iterator();
    while (it.next()) |e| {
        const before = old.get(e.key_ptr.*);
        if (before != null and before.? == e.value_ptr.*) continue;
        if (names) |list| if (n < list.len) {
            list[n] = e.key_ptr.*;
        };
        n += 1;
    }
    var old_it = old.iterator();
    while (old_it.next()) |e| {
        if (new.contains(e.key_ptr.*)) continue;
        if (names) |list| if (n < list.len) {
            list[n] = e.key_ptr.*;
        };
        n += 1;
    }
    return n;
}

/// Stat every source file the site could read: not the destination, `.git`,
/// or anything the config excludes. Only the watcher builds, so reading
/// `state.site` here needs no lock.
fn scan(state: *State, arena: Allocator) !Snapshot {
    const io = state.io;
    const site = state.site;
    const cwd = Io.Dir.cwd();
    const src_real = try cwd.realPathFileAlloc(io, site.source, arena);
    const dest_real: ?[]const u8 = cwd.realPathFileAlloc(io, site.dest, arena) catch null;
    var dir = try cwd.openDir(io, site.source, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var snapshot: Snapshot = .empty;
    while (try walker.next(io)) |entry| {
        const rel = entry.path;
        if (entry.kind == .directory) {
            const as_dir = try std.fmt.allocPrint(arena, "{s}/", .{rel});
            const is_dest = if (dest_real) |d| blk: {
                const full = try std.fs.path.join(arena, &.{ src_real, rel });
                break :blk std.mem.eql(u8, full, d);
            } else false;
            if (is_dest or std.mem.eql(u8, entry.basename, ".git") or site.isExcluded(rel) or site.isExcluded(as_dir)) walker.leave(io);
            continue;
        }
        if (site.isExcluded(rel)) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const mtime: u64 = @truncate(@as(u96, @bitCast(stat.mtime.nanoseconds)));
        try snapshot.put(arena, try arena.dupe(u8, rel), (@as(u128, stat.size) << 64) | mtime);
    }
    return snapshot;
}

// ------------------------------------------------------------------- serving

fn handleConnection(state: *State, stream: Io.net.Stream) Io.Cancelable!void {
    const io = state.io;
    defer stream.close(io);
    var read_buf: [16 * 1024]u8 = undefined;
    var write_buf: [64 * 1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);
    var server = http.Server.init(&reader.interface, &writer.interface);
    while (true) {
        var request = server.receiveHead() catch return;
        const keep_open = handleRequest(state, &request) catch return;
        if (!keep_open) return;
    }
}

const Response = struct {
    status: http.Status = .ok,
    body: []const u8 = "",
    content_type: []const u8 = "text/plain; charset=utf-8",
    location: ?[]const u8 = null,
};

/// Answer one request; false when the connection should close.
fn handleRequest(state: *State, request: *http.Server.Request) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(state.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = request.head.target;
    const path_end = std.mem.findAny(u8, target, "?#") orelse target.len;
    const raw_path = target[0..path_end];
    const query = target[path_end..];

    if (std.mem.eql(u8, raw_path, livereload_path) and state.options.livereload) {
        try liveReload(state, request, query);
        return false;
    }

    var response: Response = undefined;
    if (request.head.method != .GET and request.head.method != .HEAD) {
        response = .{ .status = .method_not_allowed, .body = "Method Not Allowed\n" };
    } else {
        state.lock.lockSharedUncancelable(state.io);
        defer state.lock.unlockShared(state.io);
        response = try resolve(state, arena, raw_path, query);
        if (state.options.livereload and std.mem.startsWith(u8, response.content_type, "text/html")) {
            response.body = try injectLiveReload(arena, response.body, state.generation.load(.acquire));
        }
    }
    if (state.site_options.verbose) std.debug.print("{s} {s} {d}\n", .{ @tagName(request.head.method), target, @backingInt(response.status) });

    var headers: [3]http.Header = undefined;
    var n: usize = 0;
    headers[n] = .{ .name = "content-type", .value = response.content_type };
    n += 1;
    headers[n] = .{ .name = "cache-control", .value = "no-store" };
    n += 1;
    if (response.location) |l| {
        headers[n] = .{ .name = "location", .value = l };
        n += 1;
    }
    try request.respond(response.body, .{ .status = response.status, .extra_headers = headers[0..n] });
    return true;
}

/// Map a request path to the built file, as Jekyll's server does.
fn resolve(state: *State, arena: Allocator, raw_path: []const u8, query: []const u8) !Response {
    const path = std.Uri.percentDecodeInPlace(try arena.dupe(u8, raw_path));
    if (path.len == 0 or path[0] != '/') return .{ .status = .bad_request, .body = "Bad Request\n" };
    var segments = std.mem.splitScalar(u8, path[1..], '/');
    while (segments.next()) |seg| {
        if (std.mem.eql(u8, seg, "..") or std.mem.findAny(u8, seg, "\\\x00") != null) return notFound(state, arena);
    }

    // The site lives under its baseurl.
    var rel = path;
    if (state.baseurl.len > 0) {
        if (std.mem.eql(u8, path, state.baseurl)) {
            return redirect(arena, raw_path, query);
        }
        if (!std.mem.startsWith(u8, path, state.baseurl) or path[state.baseurl.len] != '/') return notFound(state, arena);
        rel = path[state.baseurl.len..];
    }

    const cwd = Io.Dir.cwd();
    const io = state.io;
    const fs_path = try std.fs.path.join(arena, &.{ state.site.dest, rel[1..] });
    if (cwd.statFile(io, fs_path, .{})) |stat| {
        if (stat.kind == .directory) {
            if (!std.mem.endsWith(u8, rel, "/")) return redirect(arena, raw_path, query);
            const index = try std.fs.path.join(arena, &.{ fs_path, "index.html" });
            if (try readFile(state, arena, index)) |body| return .{ .body = body, .content_type = contentType(index) };
            return notFound(state, arena);
        }
        if (try readFile(state, arena, fs_path)) |body| return .{ .body = body, .content_type = contentType(fs_path) };
    } else |_| {
        // "/about" serves "about.html".
        if (std.fs.path.extension(rel).len == 0 and !std.mem.endsWith(u8, rel, "/")) {
            const html = try std.fmt.allocPrint(arena, "{s}.html", .{fs_path});
            if (try readFile(state, arena, html)) |body| return .{ .body = body, .content_type = contentType(html) };
        }
    }
    return notFound(state, arena);
}

fn redirect(arena: Allocator, raw_path: []const u8, query: []const u8) !Response {
    const location = try std.fmt.allocPrint(arena, "{s}/{s}", .{ raw_path, query });
    return .{ .status = .moved_permanently, .body = "Moved Permanently\n", .location = location };
}

fn notFound(state: *State, arena: Allocator) !Response {
    const page = try std.fs.path.join(arena, &.{ state.site.dest, "404.html" });
    if (try readFile(state, arena, page)) |body| return .{ .status = .not_found, .body = body, .content_type = contentType(page) };
    return .{ .status = .not_found, .body = "Not Found\n" };
}

fn readFile(state: *State, arena: Allocator, path: []const u8) !?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(state.io, path, arena, .limited(1 << 30)) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.NotDir, error.AccessDenied => null,
        else => return err,
    };
}

fn contentType(path: []const u8) []const u8 {
    const types = [_]struct { []const u8, []const u8 }{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".htm", "text/html; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".json", "application/json" },
        .{ ".map", "application/json" },
        .{ ".xml", "application/xml" },
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".md", "text/markdown; charset=utf-8" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".webp", "image/webp" },
        .{ ".avif", "image/avif" },
        .{ ".ico", "image/x-icon" },
        .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },
        .{ ".ttf", "font/ttf" },
        .{ ".otf", "font/otf" },
        .{ ".pdf", "application/pdf" },
        .{ ".mp4", "video/mp4" },
        .{ ".webm", "video/webm" },
        .{ ".mp3", "audio/mpeg" },
        .{ ".wasm", "application/wasm" },
    };
    const ext = std.fs.path.extension(path);
    for (types) |t| if (std.ascii.eqlIgnoreCase(ext, t[0])) return t[1];
    return "application/octet-stream";
}

// --------------------------------------------------------------- live reload

/// The page-side script. On each rebuild it fetches the page again and swaps
/// in the new `<body>`, keeping the scroll position, instead of reloading.
/// It falls back to a full reload when the `<head>` changed (new CSS, say).
const livereload_script =
    \\(function(P,g){
    \\function c(){var es=new EventSource(P+"?since="+g);
    \\es.onmessage=function(e){es.close();g=e.data;swap()}}
    \\function swap(){var x=scrollX,y=scrollY;
    \\fetch(location.href,{cache:"no-store"}).then(function(r){if(!r.ok)throw 0;return r.text()}).then(function(t){
    \\var d=new DOMParser().parseFromString(t,"text/html");
    \\if(d.head.innerHTML!==document.head.innerHTML)return location.reload();
    \\document.title=d.title;document.body.replaceWith(d.body);scrollTo(x,y);c()
    \\}).catch(c)}
    \\c()})
;

/// Add the reload script before `</body>` (or at the end).
fn injectLiveReload(arena: Allocator, html: []const u8, generation: u64) ![]const u8 {
    const script = try std.fmt.allocPrint(arena, "<script>{s}(\"{s}\",{d});</script>", .{ livereload_script, livereload_path, generation });
    const at = std.mem.findLast(u8, html, "</body>") orelse html.len;
    return std.mem.concat(arena, u8, &.{ html[0..at], script, html[at..] });
}

/// Hold the connection open as an event stream and send the new generation
/// once a build newer than `since` finishes.
fn liveReload(state: *State, request: *http.Server.Request, query: []const u8) !void {
    const io = state.io;
    var since = state.generation.load(.acquire);
    if (std.mem.find(u8, query, "since=")) |i| {
        const digits = query[i + "since=".len ..];
        const end = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
        since = std.fmt.parseInt(u64, digits[0..end], 10) catch since;
    }
    const out = request.server.out;
    try out.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-store\r\nconnection: close\r\n\r\n: connected\n\n");
    try out.flush();
    var ticks: usize = 0;
    while (true) {
        if (state.generation.load(.acquire) != since) {
            var buf: [48]u8 = undefined;
            try out.writeAll(try std.fmt.bufPrint(&buf, "data: {d}\n\n", .{state.generation.load(.acquire)}));
            try out.flush();
            return;
        }
        try io.sleep(.fromMilliseconds(200), .awake);
        ticks += 1;
        // A comment now and then notices closed tabs.
        if (ticks % 50 == 0) {
            try out.writeAll(": ping\n\n");
            try out.flush();
        }
    }
}

test "content types and live reload injection" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", contentType("a/index.html"));
    try std.testing.expectEqualStrings("image/png", contentType("x.PNG"));
    try std.testing.expectEqualStrings("application/octet-stream", contentType("CNAME"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try injectLiveReload(arena.allocator(), "<html><body>hi</body></html>", 3);
    try std.testing.expect(std.mem.startsWith(u8, out, "<html><body>hi<script>(function(P,g){"));
    try std.testing.expect(std.mem.endsWith(u8, out, "(\"/__hyde/livereload\",3);</script></body></html>"));
}

test "default url" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("http://localhost:4000", try defaultUrl(arena.allocator(), .{}));
    try std.testing.expectEqualStrings("http://0.0.0.0:8080", try defaultUrl(arena.allocator(), .{ .host = "0.0.0.0", .port = 8080 }));
}
