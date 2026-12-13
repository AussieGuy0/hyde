//! The site: configuration, reading the source tree into pages, collections
//! (posts included), layouts and static files, rendering them through Liquid,
//! the markdown converter and layouts, and writing the result.
const std = @import("std");
const liquid = @import("zliquid");
const yaml = @import("yaml.zig");
const util = @import("util.zig");
const markdown = @import("markdown.zig");
const filters = @import("filters.zig");
const plugin_mod = @import("plugin.zig");
pub const links = @import("links.zig");
const incremental = @import("incremental.zig");
const Plugin = plugin_mod.Plugin;
const Allocator = std.mem.Allocator;
const Value = liquid.Value;
const Time = util.Time;

pub const Error = error{BuildFailed} || Allocator.Error;

/// A layout from `_layouts`.
pub const Layout = struct {
    name: []const u8,
    path: []const u8,
    data: Value.Object,
    content: []const u8,
    /// The line of the file `content` starts on (after the front matter).
    first_line: u32 = 1,
    /// A hash of the file, for incremental rebuilds.
    source_hash: u64 = 0,
};

/// A collection of documents: `posts` or one configured under `collections:`.
pub const Collection = struct {
    site: *Site,
    label: []const u8,
    /// The collection's settings from `_config.yml` (`output`, `permalink`, ...).
    metadata: Value.Object,
    docs: std.ArrayList(*Document) = .empty,
    files: std.ArrayList(*StaticFile) = .empty,

    pub fn relativeDirectory(self: *const Collection, allocator: Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "_{s}", .{self.label});
    }

    /// Whether the collection's documents are written (`output: true`).
    pub fn writes(self: *const Collection) bool {
        if (std.mem.eql(u8, self.label, "posts")) return true;
        const v = self.metadata.get("output") orelse return false;
        return v.isTruthy();
    }

    pub fn urlTemplate(self: *const Collection) ![]const u8 {
        if (self.metadata.get("permalink")) |p| if (p == .string) return p.string;
        const site = self.site;
        const style = site.permalinkStyle();
        if (std.mem.eql(u8, self.label, "posts")) return styleToPermalink(style);
        return addPermalinkSuffix(site.arena, "/:collection/:path", style);
    }

    /// Liquid's `collection.key`. zliquid owns what a drop returns (it may
    /// free it), so this returns a copy in the render arena.
    pub fn liquidGet(self: *const Collection, allocator: Allocator, key: []const u8) !?Value {
        const v = try self.liquidGetShared(allocator, key) orelse return null;
        return try v.clone(allocator);
    }

    fn liquidGetShared(self: *const Collection, allocator: Allocator, key: []const u8) !?Value {
        if (std.mem.eql(u8, key, "label")) return .{ .string = self.label };
        if (std.mem.eql(u8, key, "docs")) return try docsValue(allocator, self.docs.items);
        if (std.mem.eql(u8, key, "files")) {
            const items = try allocator.alloc(Value, self.files.items.len);
            for (self.files.items, 0..) |f, i| items[i] = .{ .drop = liquid.Drop.of(f) };
            return .{ .array = items };
        }
        if (std.mem.eql(u8, key, "output")) return .{ .bool = self.writes() };
        if (std.mem.eql(u8, key, "relative_directory")) return .{ .string = try self.relativeDirectory(allocator) };
        if (std.mem.eql(u8, key, "directory")) return .{ .string = try std.fs.path.join(allocator, &.{ self.site.source, try self.relativeDirectory(allocator) }) };
        return self.metadata.get(key);
    }
};

/// A file copied to the destination unchanged.
pub const StaticFile = struct {
    site: *Site,
    /// Relative to the source, e.g. "media/a.png".
    relative_path: []const u8,
    /// Where it is written, relative to the destination.
    dest_path: []const u8,
    collection: ?*Collection = null,

    /// Liquid's `staticfile.key`. zliquid owns what a drop returns (it may
    /// free it), so this returns a copy in the render arena.
    pub fn liquidGet(self: *const StaticFile, allocator: Allocator, key: []const u8) !?Value {
        const v = try self.liquidGetShared(allocator, key) orelse return null;
        return try v.clone(allocator);
    }

    fn liquidGetShared(self: *const StaticFile, allocator: Allocator, key: []const u8) !?Value {
        _ = allocator;
        const base = std.fs.path.basename(self.relative_path);
        const ext = std.fs.path.extension(base);
        if (std.mem.eql(u8, key, "path")) return .{ .string = self.relative_path };
        if (std.mem.eql(u8, key, "name")) return .{ .string = base };
        if (std.mem.eql(u8, key, "extname")) return .{ .string = ext };
        if (std.mem.eql(u8, key, "basename")) return .{ .string = base[0 .. base.len - ext.len] };
        if (std.mem.eql(u8, key, "collection")) return if (self.collection) |c| Value{ .string = c.label } else .nil;
        if (std.mem.eql(u8, key, "url")) return .{ .string = self.dest_path };
        return null;
    }
};

pub const Kind = enum { page, document, excerpt };

/// A page, a collection document (posts included) or a document's excerpt.
pub const Document = struct {
    site: *Site,
    kind: Kind,
    collection: ?*Collection = null,
    /// The document an excerpt belongs to.
    parent: ?*Document = null,
    /// Relative to the source, e.g. "_posts/2020-01-01-a.md" or "about.html".
    relative_path: []const u8,
    /// For pages: the directory relative to the source ("" for the root).
    dir: []const u8 = "",
    /// The file name, e.g. "about.html".
    name: []const u8,
    /// The file name without its extension (and trailing dots).
    basename: []const u8,
    /// The extension, e.g. ".md".
    ext: []const u8,
    data: Value.Object,
    /// The source content (after front matter); replaced by the converted
    /// content while rendering, as in Jekyll.
    content: []const u8,
    /// The line of the source file the content starts on (after the front
    /// matter), for error messages.
    first_line: u32 = 1,
    output: ?[]const u8 = null,
    url: []const u8 = "",
    date: ?Time = null,
    /// A generated excerpt (documents only).
    excerpt: ?*Document = null,
    /// Whether the document is being rendered (to avoid rendering its excerpt
    /// from within itself recursively).
    rendering: bool = false,
    /// A hash of the source file (null for pages plugins make), and what
    /// rendering it depended on: for incremental rebuilds.
    source_hash: ?u64 = null,
    deps: ?*incremental.Deps = null,

    pub fn isMarkdown(self: *const Document) bool {
        return self.site.isMarkdownExt(self.ext);
    }

    pub fn outputExt(self: *const Document) []const u8 {
        if (self.isMarkdown()) return ".html";
        return self.ext;
    }

    /// Whether the content contains Liquid (Jekyll's `has_liquid_construct?`).
    fn hasLiquid(self: *const Document) bool {
        if (self.data.get("render_with_liquid")) |v| if (v == .bool and !v.bool) return false;
        return std.mem.indexOf(u8, self.content, "{{") != null or std.mem.indexOf(u8, self.content, "{%") != null;
    }

    /// The document's id (Jekyll's `Document#id`).
    pub fn id(self: *const Document, allocator: Allocator) ![]const u8 {
        const slug = if (self.data.get("slug")) |s| try s.toString(allocator) else self.basename;
        const dirname = std.fs.path.dirnamePosix(self.url) orelse "/";
        if (std.mem.eql(u8, dirname, "/")) return std.fmt.allocPrint(allocator, "/{s}", .{slug});
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dirname, slug });
    }

    /// The path under the destination the output is written to.
    pub fn destPath(self: *const Document, allocator: Allocator) ![]const u8 {
        var path = try util.unescapePath(allocator, self.url);
        const out_ext = self.outputExt();
        if (path.len > 0 and path[path.len - 1] == '/') {
            path = try std.fmt.allocPrint(allocator, "{s}index{s}", .{ path, if (self.kind == .page) out_ext else ".html" });
        } else if (!std.mem.endsWith(u8, path, out_ext)) {
            path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ path, out_ext });
        }
        return path;
    }

    /// The excerpt as Liquid sees it (`page.excerpt`): the front matter
    /// value, or the generated excerpt rendered on first use.
    fn excerptValue(self: *Document, allocator: Allocator) !Value {
        if (self.data.get("excerpt")) |v| {
            if (v == .nil) return .nil;
            return .{ .string = try v.toString(allocator) };
        }
        const ex = self.excerpt orelse return .nil;
        if (ex.output == null and !ex.rendering) {
            try self.site.renderDocument(ex);
        }
        return .{ .string = ex.output orelse ex.content };
    }

    /// Liquid's `document.key`. zliquid owns what a drop returns (it may
    /// free it), so this returns a copy in the render arena.
    pub fn liquidGet(self: *const Document, allocator: Allocator, key: []const u8) !?Value {
        const v = try self.liquidGetShared(allocator, key) orelse return null;
        return try v.clone(allocator);
    }

    fn liquidGetShared(self_const: *const Document, allocator: Allocator, key: []const u8) !?Value {
        const self: *Document = @constCast(self_const);
        const eql = std.mem.eql;
        if (eql(u8, key, "content")) return .{ .string = self.content };
        if (eql(u8, key, "url")) return .{ .string = self.url };
        if (eql(u8, key, "excerpt")) {
            if (self.kind == .excerpt) return .nil;
            return try self.excerptValue(allocator);
        }
        if (eql(u8, key, "path")) {
            if (self.data.get("path")) |p| return p;
            return .{ .string = self.relative_path };
        }
        if (eql(u8, key, "name")) {
            if (self.data.get("name")) |n| return n;
            return .{ .string = self.name };
        }
        switch (self.kind) {
            .page => {
                if (eql(u8, key, "dir")) {
                    if (self.url.len > 0 and self.url[self.url.len - 1] == '/') return .{ .string = self.url };
                    const d = std.fs.path.dirnamePosix(self.url) orelse "/";
                    return .{ .string = if (d.len > 0 and d[d.len - 1] == '/') d else try std.fmt.allocPrint(allocator, "{s}/", .{d}) };
                }
            },
            .document, .excerpt => {
                if (eql(u8, key, "output")) return if (self.output) |o| Value{ .string = o } else .nil;
                if (eql(u8, key, "relative_path")) return .{ .string = self.relative_path };
                if (eql(u8, key, "id")) return .{ .string = try self.id(allocator) };
                if (eql(u8, key, "date")) return if (self.date) |d| Value{ .string = try util.formatTime(allocator, d) } else .nil;
                if (eql(u8, key, "collection")) return if (self.collection) |c| Value{ .string = c.label } else .nil;
                if (self.kind == .document) {
                    if (eql(u8, key, "next") or eql(u8, key, "previous")) {
                        self.site.markSiteWide();
                        const c = self.collection orelse return .nil;
                        const docs = c.docs.items;
                        for (docs, 0..) |d, i| if (d == self) {
                            if (eql(u8, key, "next")) {
                                return if (i + 1 < docs.len) Value{ .drop = liquid.Drop.of(docs[i + 1]) } else .nil;
                            }
                            return if (i > 0) Value{ .drop = liquid.Drop.of(docs[i - 1]) } else .nil;
                        };
                        return .nil;
                    }
                }
            },
        }
        return self.data.get(key);
    }

    pub fn liquidWrite(self: *const Document, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // A document renders as its output, or its content.
        try w.writeAll(self.output orelse self.content);
    }
};

fn docsValue(allocator: Allocator, docs: []const *Document) !Value {
    const items = try allocator.alloc(Value, docs.len);
    for (docs, 0..) |d, i| items[i] = .{ .drop = liquid.Drop.of(d) };
    return .{ .array = items };
}

/// A file a plugin writes directly (not rendered).
pub const OutputFile = struct {
    path: []const u8,
    content: []const u8,
};

/// A Liquid tag or filter registered by the core or a plugin.
pub const TagEntry = struct { name: []const u8, tag: liquid.CustomTag };
pub const FilterEntry = struct { name: []const u8, filter: liquid.CustomFilterFn };

pub const Options = struct {
    source: []const u8 = ".",
    destination: ?[]const u8 = null,
    /// Config files, relative to the source unless absolute; defaults to
    /// `_config.yml`.
    config_files: []const []const u8 = &.{},
    /// Build time (seconds since the epoch); defaults to now.
    time: ?i64 = null,
    /// Print what is being done.
    verbose: bool = false,
    /// `jekyll.environment` (from JEKYLL_ENV).
    environment: []const u8 = "development",
    /// Replaces the config's `url`, as `hyde serve` does in development.
    url: ?[]const u8 = null,
};

pub const Site = struct {
    arena: Allocator,
    io: std.Io,
    source: []const u8,
    dest: []const u8,
    config: Value.Object,
    time: Time,
    options: Options,
    layouts: std.StringArrayHashMapUnmanaged(*Layout) = .empty,
    pages: std.ArrayList(*Document) = .empty,
    /// `posts` first, then the configured collections in order.
    collections: std.ArrayList(*Collection) = .empty,
    static_files: std.ArrayList(*StaticFile) = .empty,
    /// Files written as they are, e.g. by plugins.
    extra_files: std.ArrayList(OutputFile) = .empty,
    tags: std.ArrayList(TagEntry) = .empty,
    filters: std.ArrayList(FilterEntry) = .empty,
    all_plugins: []const Plugin,
    /// The plugins enabled for this site.
    plugins: std.ArrayList(Plugin) = .empty,
    code_highlighter: ?plugin_mod.CodeHighlighter = null,
    /// Values for plugins to keep state in, by plugin name.
    plugin_state: std.StringHashMapUnmanaged(*anyopaque) = .empty,
    /// Cached Liquid values.
    posts_value: ?Value = null,
    /// A hash of the configuration files.
    config_hash: u64 = 0,
    /// The previous build, for an incremental one (set before `build`), and
    /// what changed since.
    cache: ?*const incremental.Cache = null,
    changes: ?incremental.Changes = null,
    /// The dependencies of the document being rendered.
    tracking: ?*incremental.Deps = null,
    /// Files written (path under the destination → content hash) and static
    /// files copied, by this build.
    written: std.StringHashMapUnmanaged(u64) = .empty,
    copied: std.StringHashMapUnmanaged(incremental.FileStamp) = .empty,
    /// Content hashes of static files by URL path, for `asset_url` (null
    /// when no static file has that path).
    asset_hashes: std.StringHashMapUnmanaged(?u64) = .empty,
    /// What plugins computed this build, kept for the next (see `keepBlob`).
    blobs: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,

    pub fn init(arena: Allocator, io: std.Io, all_plugins: []const Plugin, options: Options) !*Site {
        const site = try arena.create(Site);
        const now = options.time orelse @as(i64, @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s)));
        site.* = .{
            .arena = arena,
            .io = io,
            .source = options.source,
            .dest = "",
            .config = Value.Object.init(arena),
            .time = .{ .epoch = now },
            .options = options,
            .all_plugins = all_plugins,
        };
        try site.loadConfig();
        if (options.url) |u| try site.config.put("url", .{ .string = u });
        // `time:` in the config fixes the build time, as in Jekyll.
        if (site.config.get("time")) |t| if (options.time == null) {
            const ts = try t.toString(arena);
            site.time = util.parseTime(ts, now) orelse return site.fail("invalid time '{s}' in the config", .{ts});
        };
        site.dest = if (options.destination) |d| d else blk: {
            if (site.config.get("destination")) |d| if (d == .string) break :blk d.string;
            break :blk try std.fs.path.join(arena, &.{ site.source, "_site" });
        };
        try filters.register(site);
        // Enable plugins.
        for (all_plugins) |p| {
            if (site.pluginEnabled(p)) try site.plugins.append(arena, p);
        }
        for (site.plugins.items) |p| if (p.setup) |f| try f(site);
        return site;
    }

    pub fn log(self: *const Site, comptime fmt: []const u8, args: anytype) void {
        if (!self.options.verbose) return;
        std.debug.print(fmt ++ "\n", args);
    }

    pub fn warn(_: *const Site, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("warning: " ++ fmt ++ "\n", args);
    }

    pub fn fail(_: *const Site, comptime fmt: []const u8, args: anytype) error{BuildFailed} {
        std.debug.print("error: " ++ fmt ++ "\n", args);
        return error.BuildFailed;
    }

    fn pluginEnabled(self: *Site, p: Plugin) bool {
        if (p.enabled) |f| return f(self);
        const list = self.config.get("plugins") orelse return false;
        if (list != .array) return false;
        for (list.array) |item| {
            if (item != .string) continue;
            for (p.names) |n| if (std.mem.eql(u8, n, item.string)) return true;
        }
        return false;
    }

    /// Register a Liquid tag for every template the site renders.
    pub fn registerTag(self: *Site, name: []const u8, tag: liquid.CustomTag) !void {
        try self.tags.append(self.arena, .{ .name = name, .tag = tag });
    }

    /// Register a Liquid filter for every template the site renders.
    pub fn registerFilter(self: *Site, name: []const u8, f: liquid.CustomFilterFn) !void {
        try self.filters.append(self.arena, .{ .name = name, .filter = f });
    }

    // ---------------------------------------------------------------- config

    fn loadConfig(self: *Site) !void {
        const a = self.arena;
        const defaults =
            \\source: .
            \\collections_dir: ""
            \\layouts_dir: _layouts
            \\data_dir: _data
            \\includes_dir: _includes
            \\collections: {}
            \\include: [".htaccess"]
            \\exclude: []
            \\keep_files: [".git", ".svn"]
            \\encoding: utf-8
            \\markdown_ext: "markdown,mkdown,mkdn,mkd,md"
            \\future: false
            \\unpublished: false
            \\plugins: []
            \\markdown: kramdown
            \\highlighter: rouge
            \\excerpt_separator: "\n\n"
            \\baseurl:
            \\permalink: date
            \\timezone:
            \\defaults: []
            \\kramdown:
            \\  auto_ids: true
            \\  entity_output: as_char
            \\  smart_quotes: "lsquo,rsquo,ldquo,rdquo"
            \\  input: GFM
            \\  hard_wrap: false
            \\
        ;
        const d = try yaml.parse(a, defaults);
        self.config = d.object;
        const files: []const []const u8 = if (self.options.config_files.len > 0) self.options.config_files else &.{"_config.yml"};
        for (files) |f| {
            const path = if (std.fs.path.isAbsolute(f)) f else try std.fs.path.join(a, &.{ self.source, f });
            const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(16 << 20)) catch |err| {
                if (err == error.FileNotFound and self.options.config_files.len == 0) continue;
                return self.fail("could not read config {s}: {s}", .{ path, @errorName(err) });
            };
            self.config_hash = std.hash.Wyhash.hash(self.config_hash, text);
            var diag: yaml.Diagnostic = .{};
            const v = yaml.parseDiag(a, text, &diag) catch |err| switch (err) {
                error.InvalidYaml => return self.fail("{s}:{d}: {s}", .{ path, diag.line, diag.message }),
                else => |e| return e,
            };
            if (v == .object) try deepMerge(a, &self.config, v.object);
        }
        // Jekyll always excludes these.
        const default_excludes = [_][]const u8{ ".sass-cache", ".jekyll-cache", "gemfiles", "Gemfile", "Gemfile.lock", "node_modules", "vendor/bundle/", "vendor/cache/", "vendor/gems/", "vendor/ruby/" };
        var excludes = std.ArrayList(Value).empty;
        if (self.config.get("exclude")) |e| if (e == .array) try excludes.appendSlice(a, e.array);
        for (default_excludes) |x| try excludes.append(a, .{ .string = x });
        try self.config.put("exclude", .{ .array = excludes.items });
        // `posts` is always a collection.
        var colls = if (self.config.get("collections")) |c| switch (c) {
            .object => |o| o,
            .array => |arr| blk: {
                var o = Value.Object.init(a);
                for (arr) |item| if (item == .string) try o.put(item.string, .{ .object = Value.Object.init(a) });
                break :blk o;
            },
            else => Value.Object.init(a),
        } else Value.Object.init(a);
        if (!colls.contains("posts")) {
            var posts = Value.Object.init(a);
            try posts.put("output", .{ .bool = true });
            var reordered = Value.Object.init(a);
            try reordered.put("posts", .{ .object = posts });
            var it = colls.iterator();
            while (it.next()) |e| try reordered.put(e.key_ptr.*, e.value_ptr.*);
            colls = reordered;
        }
        try self.config.put("collections", .{ .object = colls });
        if (self.config.get("timezone")) |tz| if (tz == .string and !std.mem.eql(u8, tz.string, "UTC") and !std.mem.eql(u8, tz.string, "Etc/UTC")) {
            self.warn("timezone '{s}' is not supported; using UTC", .{tz.string});
        };
    }

    fn configString(self: *const Site, key: []const u8) ?[]const u8 {
        const v = self.config.get(key) orelse return null;
        return if (v == .string) v.string else null;
    }

    pub fn permalinkStyle(self: *const Site) []const u8 {
        return self.configString("permalink") orelse "date";
    }

    pub fn baseurl(self: *const Site) []const u8 {
        return self.configString("baseurl") orelse "";
    }

    pub fn isMarkdownExt(self: *const Site, ext: []const u8) bool {
        if (ext.len < 2) return false;
        const list = self.configString("markdown_ext") orelse "markdown,mkdown,mkdn,mkd,md";
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |e| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, e, " "), ext[1..])) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------- reading

    /// Read the source tree.
    pub fn read(self: *Site) !void {
        try self.readLayouts();
        // Collections (posts first).
        const colls = self.config.get("collections").?.object;
        var it = colls.iterator();
        while (it.next()) |e| {
            const c = try self.arena.create(Collection);
            c.* = .{ .site = self, .label = e.key_ptr.*, .metadata = if (e.value_ptr.* == .object) e.value_ptr.object else Value.Object.init(self.arena) };
            try self.collections.append(self.arena, c);
            try self.readCollection(c);
        }
        try self.readDirectory("");
        std.mem.sort(*Document, self.pages.items, {}, struct {
            fn lt(_: void, a: *Document, b: *Document) bool {
                return std.mem.lessThan(u8, a.relative_path, b.relative_path);
            }
        }.lt);
        std.mem.sort(*StaticFile, self.static_files.items, {}, struct {
            fn lt(_: void, a: *StaticFile, b: *StaticFile) bool {
                return std.mem.lessThan(u8, a.relative_path, b.relative_path);
            }
        }.lt);
        for (self.plugins.items) |p| if (p.generate) |f| try f(self);
    }

    fn readFile(self: *Site, rel: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.arena, &.{ self.source, rel });
        var data = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(64 << 20)) catch |err|
            return self.fail("could not read {s}: {s}", .{ path, @errorName(err) });
        if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) data = data[3..];
        return data;
    }

    /// Split front matter from content. Null when the file has none.
    pub fn splitFrontMatter(text: []const u8) ?struct { yaml: []const u8, content: []const u8 } {
        if (!std.mem.startsWith(u8, text, "---")) return null;
        var i: usize = 3;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r')) i += 1;
        if (i >= text.len or text[i] != '\n') return null;
        const yaml_start = i + 1;
        // Find a line that is "---" or "..." (with optional trailing space).
        var line_start = yaml_start;
        while (line_start <= text.len) {
            const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n');
            const line_end = nl orelse text.len;
            const line = std.mem.trimEnd(u8, text[line_start..line_end], " \t\r");
            if (std.mem.eql(u8, line, "---") or std.mem.eql(u8, line, "...")) {
                // Jekyll's `^(---|\.\.\.)\s*$\n?`: the greedy `\s*` also
                // swallows the blank lines after the delimiter.
                const rest_start = line_start + 3;
                var k = rest_start;
                var last_eol = rest_start;
                while (k < text.len and std.ascii.isWhitespace(text[k])) : (k += 1) {
                    if (text[k] == '\n') last_eol = k;
                }
                const eol = if (k == text.len) k else last_eol;
                const content_start = if (eol < text.len and text[eol] == '\n') eol + 1 else eol;
                return .{ .yaml = text[yaml_start..line_start], .content = text[content_start..] };
            }
            if (nl == null) break;
            line_start = nl.? + 1;
        }
        return null;
    }

    const FrontMatter = struct {
        data: Value.Object,
        content: []const u8,
        has: bool,
        /// The line the content starts on.
        first_line: u32 = 1,
    };

    fn parseFrontMatter(self: *Site, rel: []const u8, text: []const u8) !FrontMatter {
        const fm = splitFrontMatter(text) orelse return .{ .data = Value.Object.init(self.arena), .content = text, .has = false };
        const first_line: u32 = @intCast(std.mem.count(u8, text[0 .. text.len - fm.content.len], "\n") + 1);
        var diag: yaml.Diagnostic = .{};
        const v = yaml.parseDiag(self.arena, fm.yaml, &diag) catch |err| switch (err) {
            // The front matter starts on the line after the opening "---".
            error.InvalidYaml => return self.fail("{s}:{d}: invalid front matter: {s}", .{ rel, diag.line + 1, diag.message }),
            else => |e| return e,
        };
        return .{ .data = if (v == .object) v.object else Value.Object.init(self.arena), .content = fm.content, .has = true, .first_line = first_line };
    }

    fn readLayouts(self: *Site) !void {
        const dir_name = self.configString("layouts_dir") orelse "_layouts";
        const files = try self.listFiles(dir_name, false);
        for (files) |rel| {
            const text = try self.readFile(rel);
            const fm = try self.parseFrontMatter(rel, text);
            const base = std.fs.path.basename(rel);
            const inner = rel[dir_name.len + 1 ..];
            const name = inner[0 .. inner.len - std.fs.path.extension(base).len];
            const layout = try self.arena.create(Layout);
            layout.* = .{ .name = name, .path = rel, .data = fm.data, .content = fm.content, .first_line = fm.first_line, .source_hash = incremental.hash(text) };
            try self.layouts.put(self.arena, name, layout);
        }
    }

    /// Files under `rel_dir` (relative to the source), sorted, as paths
    /// relative to the source. With `filter`, Jekyll's entry filter applies.
    fn listFiles(self: *Site, rel_dir: []const u8, filter: bool) ![]const []const u8 {
        const path = try std.fs.path.join(self.arena, &.{ self.source, rel_dir });
        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch return &.{};
        defer dir.close(self.io);
        var out = std.ArrayList([]const u8).empty;
        var walker = try dir.walk(self.arena);
        defer walker.deinit();
        while (try walker.next(self.io)) |entry| {
            const rel = try std.fs.path.join(self.arena, &.{ rel_dir, entry.path });
            if (filter and self.isFiltered(rel, entry.basename)) {
                if (entry.kind == .directory) walker.leave(self.io);
                continue;
            }
            if (entry.kind == .file or entry.kind == .sym_link) try out.append(self.arena, rel);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        return out.items;
    }

    fn matchesAny(self: *Site, key: []const u8, rel: []const u8) bool {
        const list = self.config.get(key) orelse return false;
        if (list != .array) return false;
        for (list.array) |p| {
            if (p != .string) continue;
            if (util.fnmatch(p.string, rel) or std.mem.startsWith(u8, rel, p.string)) return true;
        }
        return false;
    }

    /// Whether the config's `exclude` covers this source path (and `include`
    /// doesn't bring it back).
    pub fn isExcluded(self: *Site, rel: []const u8) bool {
        const base = std.fs.path.basename(rel);
        if (self.matchesAny("include", rel) or self.matchesAny("include", base)) return false;
        return self.matchesAny("exclude", rel);
    }

    /// Jekyll's EntryFilter: whether to skip this entry.
    fn isFiltered(self: *Site, rel: []const u8, base: []const u8) bool {
        if (std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return true;
        const included = self.matchesAny("include", rel) or self.matchesAny("include", base);
        if (self.matchesAny("exclude", rel) and !included) return true;
        if (included) return false;
        if (base.len > 0 and (base[0] == '.' or base[0] == '_' or base[0] == '#' or base[0] == '~')) return true;
        if (base.len > 0 and base[base.len - 1] == '~') return true;
        return false;
    }

    /// Read pages and static files from the source (outside special dirs).
    fn readDirectory(self: *Site, rel_dir: []const u8) !void {
        const files = try self.listFiles(rel_dir, true);
        // The destination is never read.
        // std.fs.path.relative needs an absolute working directory.
        const cwd = try std.process.currentPathAlloc(self.io, self.arena);
        const dest_rel = std.fs.path.relative(self.arena, cwd, null, self.source, self.dest) catch "";
        for (files) |rel| {
            if (dest_rel.len > 0 and (std.mem.eql(u8, rel, dest_rel) or (std.mem.startsWith(u8, rel, dest_rel) and rel.len > dest_rel.len and rel[dest_rel.len] == '/'))) continue;
            const text = try self.readFile(rel);
            const fm = try self.parseFrontMatter(rel, text);
            if (!fm.has) {
                const sf = try self.arena.create(StaticFile);
                sf.* = .{ .site = self, .relative_path = rel, .dest_path = try std.fmt.allocPrint(self.arena, "/{s}", .{rel}) };
                try self.static_files.append(self.arena, sf);
                continue;
            }
            const dir = std.fs.path.dirname(rel) orelse "";
            const doc = try self.newPage(dir, std.fs.path.basename(rel), fm.data, fm.content);
            doc.first_line = fm.first_line;
            doc.source_hash = incremental.hash(text);
            if (!self.publishes(doc)) continue;
            try self.pages.append(self.arena, doc);
        }
    }

    /// Make a page (also for plugins: a page without a source file). `dir`
    /// is relative to the source ("" for the root).
    pub fn newPage(self: *Site, dir: []const u8, name: []const u8, data: Value.Object, content: []const u8) !*Document {
        const ext = std.fs.path.extension(name);
        const doc = try self.arena.create(Document);
        doc.* = .{
            .site = self,
            .kind = .page,
            .relative_path = if (dir.len == 0) name else try std.fs.path.join(self.arena, &.{ dir, name }),
            .dir = dir,
            .name = name,
            .basename = std.mem.trimEnd(u8, name[0 .. name.len - ext.len], "."),
            .ext = ext,
            .data = data,
            .content = content,
        };
        doc.url = try self.pageUrl(doc);
        return doc;
    }

    fn pageUrl(self: *Site, doc: *Document) ![]const u8 {
        const a = self.arena;
        if (doc.data.get("permalink")) |p| if (p == .string) return util.sanitizeUrl(a, p.string);
        const out_ext = doc.outputExt();
        const html = std.mem.eql(u8, out_ext, ".html") or std.mem.eql(u8, out_ext, ".htm") or std.mem.eql(u8, out_ext, ".xhtml");
        const template: []const u8 = if (!html)
            "/:path/:basename:output_ext"
        else if (std.mem.eql(u8, doc.basename, "index"))
            "/:path/"
        else
            try addPermalinkSuffix(a, "/:path/:basename", self.permalinkStyle());
        const path = if (doc.dir.len == 0) "" else try std.fmt.allocPrint(a, "/{s}", .{doc.dir});
        var url = try replaceAll(a, template, ":path", try util.escapePath(a, path));
        url = try replaceAll(a, url, ":basename", try util.escapePath(a, doc.basename));
        url = try replaceAll(a, url, ":output_ext", out_ext);
        return util.sanitizeUrl(a, url);
    }

    fn readCollection(self: *Site, c: *Collection) !void {
        const a = self.arena;
        const rel_dir = try c.relativeDirectory(a);
        const is_posts = std.mem.eql(u8, c.label, "posts");
        const files = try self.listFiles(rel_dir, false);
        for (files) |rel| {
            const inner = rel[rel_dir.len + 1 ..];
            // Skip special entries within the collection.
            var skip = false;
            var parts = std.mem.splitScalar(u8, inner, '/');
            while (parts.next()) |part| if (self.isFiltered(rel, part)) {
                skip = true;
            };
            if (skip) continue;
            const base = std.fs.path.basename(rel);
            if (is_posts and dateFromFilename(base) == null) continue;
            const text = try self.readFile(rel);
            const fm = try self.parseFrontMatter(rel, text);
            if (!fm.has and !is_posts) {
                const sf = try a.create(StaticFile);
                sf.* = .{ .site = self, .relative_path = rel, .dest_path = try std.fmt.allocPrint(a, "/{s}/{s}", .{ c.label, inner }), .collection = c };
                try c.files.append(a, sf);
                continue;
            }
            const doc = try self.newDocument(c, rel, fm.data, fm.content);
            doc.first_line = fm.first_line;
            doc.source_hash = incremental.hash(text);
            if (doc.excerpt) |ex| ex.first_line = fm.first_line;
            if (!self.publishes(doc)) continue;
            try c.docs.append(a, doc);
        }
        std.mem.sort(*Document, c.docs.items, {}, docLessThan);
    }

    fn docLessThan(_: void, a: *Document, b: *Document) bool {
        const ae = if (a.date) |d| d.epoch else 0;
        const be = if (b.date) |d| d.epoch else 0;
        if (ae != be) return ae < be;
        return std.mem.lessThan(u8, a.relative_path, b.relative_path);
    }

    /// Whether a document is published (not `published: false`, not in the future).
    fn publishes(self: *Site, doc: *Document) bool {
        if (doc.data.get("published")) |p| if (p == .bool and !p.bool) {
            const unpublished = if (self.config.get("unpublished")) |u| u.isTruthy() else false;
            if (!unpublished) return false;
        };
        if (doc.kind == .document) if (doc.date) |d| {
            const future = if (self.config.get("future")) |f| f.isTruthy() else false;
            if (!future and d.epoch > self.time.epoch) return false;
        };
        return true;
    }

    /// Make a collection document (also for plugins).
    pub fn newDocument(self: *Site, c: *Collection, rel: []const u8, data_in: Value.Object, content: []const u8) !*Document {
        const a = self.arena;
        var data = data_in;
        const name = std.fs.path.basename(rel);
        const ext = std.fs.path.extension(name);
        const doc = try a.create(Document);
        doc.* = .{
            .site = self,
            .kind = .document,
            .collection = c,
            .relative_path = rel,
            .name = name,
            .basename = std.mem.trimEnd(u8, name[0 .. name.len - ext.len], "."),
            .ext = ext,
            .data = data,
            .content = content,
        };
        // Date from front matter, else the file name, else the build time.
        if (data.get("date")) |d| {
            const s = try d.toString(a);
            doc.date = util.parseTime(s, self.time.epoch) orelse return self.fail("invalid date '{s}' in {s}", .{ s, rel });
        }
        var slug = doc.basename;
        if (dateFromFilename(name)) |m| {
            if (doc.date == null) doc.date = util.parseTime(m.date, self.time.epoch);
            slug = m.slug;
        }
        if (doc.date == null) doc.date = self.time;
        slug = std.mem.trimEnd(u8, slug, ".");
        if (data.get("title") == null) try data.put("title", .{ .string = try util.titleizeSlug(a, slug) });
        if (data.get("slug") == null) try data.put("slug", .{ .string = slug });
        if (data.get("ext") == null) try data.put("ext", .{ .string = ext });
        // categories and tags.
        var cats = std.ArrayList(Value).empty;
        if (data.get("categories")) |v| try appendArray(a, &cats, v);
        if (pluralized(data, "category", "categories")) |v| try appendArray(a, &cats, v);
        try data.put("categories", .{ .array = try uniqStrings(a, cats.items) });
        var tags = std.ArrayList(Value).empty;
        if (pluralized(data, "tag", "tags")) |v| try appendArray(a, &tags, v);
        try data.put("tags", .{ .array = tags.items });
        doc.data = data;
        doc.url = try self.documentUrl(doc, slug);
        // The excerpt.
        const sep = blk: {
            if (data.get("excerpt_separator")) |s| break :blk try s.toString(a);
            if (self.config.get("excerpt_separator")) |s| break :blk try s.toString(a);
            break :blk "";
        };
        if (sep.len > 0 and data.get("excerpt") == null) {
            const ex = try a.create(Document);
            var ex_data = Value.Object.init(a);
            var dit = data.iterator();
            while (dit.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "layout") or std.mem.eql(u8, e.key_ptr.*, "excerpt")) continue;
                try ex_data.put(e.key_ptr.*, e.value_ptr.*);
            }
            ex.* = doc.*;
            ex.kind = .excerpt;
            ex.parent = doc;
            ex.data = ex_data;
            ex.relative_path = try std.fmt.allocPrint(a, "{s}/#excerpt", .{rel});
            ex.content = try extractExcerpt(a, content, sep);
            doc.excerpt = ex;
        }
        return doc;
    }

    fn documentUrl(self: *Site, doc: *Document, slug: []const u8) ![]const u8 {
        const a = self.arena;
        const c = doc.collection.?;
        if (doc.data.get("permalink")) |p| if (p == .string) return util.sanitizeUrl(a, try self.fillUrlTemplate(doc, slug, p.string));
        return util.sanitizeUrl(a, try self.fillUrlTemplate(doc, slug, try c.urlTemplate()));
    }

    /// Replace `:placeholders` as Jekyll's UrlDrop does.
    fn fillUrlTemplate(self: *Site, doc: *Document, slug: []const u8, template: []const u8) ![]const u8 {
        const a = self.arena;
        var out = std.ArrayList(u8).empty;
        var i: usize = 0;
        while (i < template.len) {
            if (template[i] != ':') {
                try out.append(a, template[i]);
                i += 1;
                continue;
            }
            var j = i + 1;
            while (j < template.len and (std.ascii.isLower(template[j]) or template[j] == '_')) j += 1;
            const name = template[i + 1 .. j];
            const value = try self.urlPlaceholder(doc, slug, name) orelse blk: {
                if (name.len > 0 and name[name.len - 1] == '_') {
                    if (try self.urlPlaceholder(doc, slug, name[0 .. name.len - 1])) |v| break :blk v;
                }
                return self.fail("the URL template has no ':{s}' placeholder ({s})", .{ name, doc.relative_path });
            };
            try out.appendSlice(a, try util.escapePath(a, value));
            i = j;
        }
        return out.items;
    }

    fn urlPlaceholder(self: *Site, doc: *Document, slug: []const u8, name: []const u8) !?[]const u8 {
        const a = self.arena;
        const eql = std.mem.eql;
        const d = doc.date orelse self.time;
        const fmt = struct {
            fn f(al: Allocator, t: Time, s: []const u8) ![]const u8 {
                return liquid.date.strftime(al, t, s);
            }
        }.f;
        if (eql(u8, name, "collection")) return doc.collection.?.label;
        if (eql(u8, name, "path")) {
            const rel_dir = try doc.collection.?.relativeDirectory(a);
            const no_ext = doc.relative_path[0 .. doc.relative_path.len - doc.ext.len];
            const p = if (std.mem.indexOf(u8, no_ext, rel_dir)) |idx|
                try std.mem.concat(a, u8, &.{ no_ext[0..idx], no_ext[idx + rel_dir.len ..] })
            else
                no_ext;
            return std.mem.trimEnd(u8, p, ".");
        }
        if (eql(u8, name, "name")) return try util.slugify(a, doc.basename, .default, false);
        if (eql(u8, name, "title")) {
            const s = if (doc.data.get("slug")) |v| try v.toString(a) else slug;
            return try util.slugify(a, s, .pretty, true);
        }
        if (eql(u8, name, "slug")) {
            const s = if (doc.data.get("slug")) |v| try v.toString(a) else doc.basename;
            return try util.slugify(a, s, .default, false);
        }
        if (eql(u8, name, "categories")) {
            var out = std.ArrayList(u8).empty;
            if (doc.data.get("categories")) |v| if (v == .array) for (v.array, 0..) |cat, idx| {
                if (idx > 0) try out.append(a, '/');
                const s = try cat.toString(a);
                for (s) |ch| try out.append(a, std.ascii.toLower(ch));
            };
            return out.items;
        }
        if (eql(u8, name, "output_ext")) return doc.outputExt();
        const date_fmts = [_]struct { []const u8, []const u8 }{
            .{ "year", "%Y" },        .{ "month", "%m" },      .{ "day", "%d" },        .{ "hour", "%H" },
            .{ "minute", "%M" },      .{ "second", "%S" },     .{ "i_day", "%-d" },     .{ "i_month", "%-m" },
            .{ "short_month", "%b" }, .{ "long_month", "%B" }, .{ "short_year", "%y" }, .{ "w_year", "%G" },
            .{ "week", "%V" },        .{ "w_day", "%u" },      .{ "short_day", "%a" },  .{ "long_day", "%A" },
            .{ "y_day", "%j" },
        };
        for (date_fmts) |df| if (eql(u8, name, df[0])) return try fmt(a, d, df[1]);
        return null;
    }

    // ---------------------------------------------------------------- rendering

    /// Render every document and page, as Jekyll does: collections (posts
    /// first), then pages.
    ///
    /// With `cache` set, documents whose previous rendering still holds are
    /// reused instead (see incremental.zig).
    pub fn render(self: *Site) !void {
        // After a configuration change, everything is rendered again.
        if (self.cache) |c| if (c.config_hash == self.config_hash) {
            self.changes = try incremental.Changes.compute(self.arena, c, self);
        };
        for (self.collections.items) |c| {
            for (c.docs.items) |doc| try self.renderOrReuse(doc);
        }
        for (self.pages.items) |doc| try self.renderOrReuse(doc);
    }

    fn renderOrReuse(self: *Site, doc: *Document) !void {
        if (self.changes) |*ch| {
            if (try ch.reuse(self.cache.?, self, doc)) return;
            ch.rendered += 1;
        }
        try self.renderDocument(doc);
    }

    /// Note that the document being rendered reads site-wide lists.
    pub fn markSiteWide(self: *Site) void {
        if (self.tracking) |d| d.site_wide = true;
    }

    fn trackLayout(self: *Site, name: ?Value) !void {
        const n = name orelse return;
        if (n != .string) return;
        if (self.tracking) |d| try d.addLayout(self.arena, n.string);
    }

    /// Render one document: Liquid, then the converter, then layouts.
    pub fn renderDocument(self: *Site, doc: *Document) !void {
        doc.rendering = true;
        defer doc.rendering = false;
        // An excerpt's dependencies are its document's.
        const owner = doc.parent orelse doc;
        if (owner.deps == null) {
            owner.deps = try self.arena.create(incremental.Deps);
            owner.deps.?.* = .{};
        }
        const saved_tracking = self.tracking;
        self.tracking = owner.deps;
        defer self.tracking = saved_tracking;
        if (doc.kind != .excerpt) try self.trackLayout(doc.data.get("layout"));
        self.log("Rendering: {s}", .{doc.relative_path});
        var layout_data: ?Value.Object = null;
        if (doc.kind != .excerpt) {
            if (self.layoutFor(doc.data.get("layout"))) |l| layout_data = l.data;
        }
        var content = doc.content;
        if (doc.hasLiquid()) {
            const label = if (doc.parent) |p| p.relative_path else doc.relative_path;
            content = try self.renderLiquid(.{ .text = content, .label = label, .first_line = doc.first_line }, doc, null, layout_data);
        }
        content = try self.convert(doc, content);
        doc.content = content;
        if (doc.kind != .excerpt) {
            content = try self.placeInLayouts(doc, content);
        }
        doc.output = content;
        for (self.plugins.items) |p| if (p.post_render) |f| try f(self, doc);
    }

    fn layoutFor(self: *Site, name: ?Value) ?*Layout {
        const n = name orelse return null;
        if (n != .string) return null;
        return self.layouts.get(n.string);
    }

    /// Convert content by the document's extension (markdown to HTML).
    fn convert(self: *Site, doc: *Document, content: []const u8) ![]const u8 {
        if (doc.isMarkdown()) return self.markdownify(content);
        return content;
    }

    /// Convert markdown to HTML with the site's settings.
    pub fn markdownify(self: *Site, content: []const u8) ![]const u8 {
        return markdown.render(self.arena, content, .{ .highlighter = self.code_highlighter }) catch |err|
            return self.fail("markdown conversion failed: {s}", .{@errorName(err)});
    }

    fn placeInLayouts(self: *Site, doc: *Document, content: []const u8) ![]const u8 {
        var output = content;
        var layout = self.layoutFor(doc.data.get("layout")) orelse {
            if (doc.data.get("layout")) |l| if (l == .string and !std.mem.eql(u8, l.string, "none") and !std.mem.eql(u8, l.string, "null")) {
                self.warn("layout '{s}' requested in {s} does not exist", .{ l.string, doc.relative_path });
            };
            return output;
        };
        var used = std.ArrayList(*Layout).empty;
        try used.append(self.arena, layout);
        var merged = Value.Object.init(self.arena);
        while (true) {
            var next_merged = Value.Object.init(self.arena);
            var it = layout.data.iterator();
            while (it.next()) |e| try next_merged.put(e.key_ptr.*, e.value_ptr.*);
            try deepMerge(self.arena, &next_merged, merged);
            merged = next_merged;
            output = try self.renderLiquid(.{ .text = layout.content, .label = layout.path, .first_line = layout.first_line }, doc, output, merged);
            try self.trackLayout(layout.data.get("layout"));
            const next = self.layoutFor(layout.data.get("layout")) orelse break;
            for (used.items) |u| if (u == next) return output;
            try used.append(self.arena, next);
            layout = next;
        }
        return output;
    }

    /// Render Liquid with the site payload: `site`, `page`, and `content` and
    /// `layout` when given.
    pub fn renderLiquid(self: *Site, source: Source, page: ?*Document, content: ?[]const u8, layout: ?Value.Object) ![]const u8 {
        var vars = std.ArrayList(Var).empty;
        try vars.append(self.arena, .{ .name = "page", .value = if (page) |p| Value{ .drop = liquid.Drop.of(p) } else .nil });
        if (content) |c| try vars.append(self.arena, .{ .name = "content", .value = .{ .string = c } });
        try vars.append(self.arena, .{ .name = "layout", .value = if (layout) |l| Value{ .object = l } else .nil });
        // In Markdown, `{% highlight %}` output is marked as raw HTML.
        if (page) |p| if (p.isMarkdown()) {
            try vars.append(self.arena, .{ .name = "highlighter_prefix", .value = .{ .string = markdown.raw_open } });
            try vars.append(self.arena, .{ .name = "highlighter_suffix", .value = .{ .string = markdown.raw_close } });
        };
        return self.renderSource(source, vars.items);
    }

    pub const Var = struct { name: []const u8, value: Value };

    /// A Liquid template's text, and where it comes from, for error messages.
    pub const Source = struct {
        text: []const u8,
        /// The file it is in (relative to the source), or another label.
        label: []const u8,
        /// The line of the file the text starts on.
        first_line: u32 = 1,
    };

    /// Render a Liquid template with the site's tags and filters. Besides
    /// `vars`, templates see `site`, `jekyll`, `hyde` and `paginator`.
    pub fn renderTemplate(self: *Site, source: []const u8, label: []const u8, vars: []const Var) ![]const u8 {
        return self.renderSource(.{ .text = source, .label = label }, vars);
    }

    /// `renderTemplate` for a template that starts partway into a file.
    pub fn renderSource(self: *Site, src: Source, vars: []const Var) ![]const u8 {
        const source = src.text;
        var render_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer render_arena.deinit();
        const ra = render_arena.allocator();
        var tmpl = liquid.Template.init(ra);
        // Unknown tags, unclosed blocks and stray tokens are errors.
        tmpl.strict = true;
        for (self.tags.items) |t| try tmpl.registerTag(t.name, t.tag);
        for (self.filters.items) |f| try tmpl.registerFilter(f.name, f.filter);
        tmpl.parse(source) catch |err| {
            if (err != error.SyntaxError) return self.fail("could not parse {s}: {s}", .{ src.label, @errorName(err) });
            const message = tmpl.parse_error_message orelse tmpl.parse_error orelse @errorName(err);
            return self.templateError(src, tmpl.parse_error_position, "Liquid syntax error", message);
        };
        var ctx = try liquid.Context.init(ra);
        ctx.now = self.time.epoch;
        try ctx.set("site", .{ .drop = liquid.Drop.of(self) });
        try ctx.set("paginator", .nil);
        try ctx.set("highlighter_prefix", .nil);
        try ctx.set("highlighter_suffix", .nil);
        try ctx.set("jekyll", try self.jekyllValue());
        try ctx.set("hyde", try self.jekyllValue());
        for (vars) |v| try ctx.set(v.name, v.value);
        return tmpl.renderWithContext(self.arena, &ctx) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.BuildFailed) return error.BuildFailed;
            const message = ctx.takeErrorDetail() orelse liquid.errorMessage(err);
            if (ctx.error_template) |partial| {
                return self.fail("{s}: Liquid error in '{s}' (line {d}): {s}", .{ src.label, partial, ctx.error_line, message });
            }
            return self.templateError(src, .{ .line = ctx.error_line, .column = ctx.error_column }, "Liquid error", message);
        };
    }

    /// Report a template error at `pos` (in the template's text) as
    /// "file:line:column: kind: message", with the line and a caret under
    /// the column.
    fn templateError(self: *Site, src: Source, pos: liquid.Template.Position, kind: []const u8, message: []const u8) error{BuildFailed} {
        if (pos.line == 0) return self.fail("{s}: {s}: {s}", .{ src.label, kind, message });
        const file_line = pos.line + src.first_line - 1;
        var snippet: []const u8 = "";
        if (util.templateSnippet(self.arena, src.text, pos.line, pos.column, file_line)) |sn| snippet = std.mem.trimEnd(u8, sn, "\n") else |_| {}
        if (pos.column == 0) return self.fail("{s}:{d}: {s}: {s}\n{s}", .{ src.label, file_line, kind, message, snippet });
        return self.fail("{s}:{d}:{d}: {s}: {s}\n{s}", .{ src.label, file_line, pos.column, kind, message, snippet });
    }

    pub const version = "0.1.0";

    /// `jekyll` / `hyde`: the generator's version and environment.
    fn jekyllValue(self: *Site) !Value {
        var obj = Value.Object.init(self.arena);
        try obj.put("version", .{ .string = version });
        try obj.put("environment", .{ .string = self.options.environment });
        return .{ .object = obj };
    }

    /// Add a layout (e.g. a plugin's built-in one), unless the site has one
    /// of that name.
    pub fn addLayout(self: *Site, name: []const u8, data: Value.Object, content: []const u8) !void {
        if (self.layouts.contains(name)) return;
        const layout = try self.arena.create(Layout);
        layout.* = .{ .name = name, .path = name, .data = data, .content = content };
        try self.layouts.put(self.arena, name, layout);
    }

    // ---------------------------------------------------------------- liquid

    /// Liquid's `site.key`. zliquid owns what a drop returns (it may
    /// free it), so this returns a copy in the render arena.
    pub fn liquidGet(self: *const Site, allocator: Allocator, key: []const u8) !?Value {
        const v = try self.liquidGetShared(allocator, key) orelse return null;
        return try v.clone(allocator);
    }

    fn liquidGetShared(self_const: *const Site, allocator: Allocator, key: []const u8) !?Value {
        const self: *Site = @constCast(self_const);
        const eql = std.mem.eql;
        if (eql(u8, key, "time")) return .{ .string = try util.formatTime(allocator, self.time) };
        if (eql(u8, key, "posts")) {
            self.markSiteWide();
            if (self.posts_value == null) {
                const posts = self.collection("posts").?.docs.items;
                const items = try self.arena.alloc(Value, posts.len);
                for (posts, 0..) |d, i| items[posts.len - 1 - i] = .{ .drop = liquid.Drop.of(d) };
                self.posts_value = .{ .array = items };
            }
            return self.posts_value;
        }
        if (eql(u8, key, "pages")) {
            self.markSiteWide();
            return try docsValue(allocator, self.pages.items);
        }
        if (eql(u8, key, "html_pages")) {
            self.markSiteWide();
            var list = std.ArrayList(*Document).empty;
            for (self.pages.items) |p| {
                const ext = p.outputExt();
                if (std.mem.eql(u8, ext, ".html") or std.mem.eql(u8, ext, ".htm") or std.mem.eql(u8, ext, ".xhtml") or std.mem.endsWith(u8, p.url, "/")) try list.append(allocator, p);
            }
            return try docsValue(allocator, list.items);
        }
        if (eql(u8, key, "static_files")) {
            self.markSiteWide();
            const items = try allocator.alloc(Value, self.static_files.items.len);
            for (self.static_files.items, 0..) |f, i| items[i] = .{ .drop = liquid.Drop.of(f) };
            return .{ .array = items };
        }
        if (eql(u8, key, "collections")) {
            self.markSiteWide();
            const sorted = try allocator.dupe(*Collection, self.collections.items);
            std.mem.sort(*Collection, sorted, {}, struct {
                fn lt(_: void, a: *Collection, b: *Collection) bool {
                    return std.mem.lessThan(u8, a.label, b.label);
                }
            }.lt);
            const items = try allocator.alloc(Value, sorted.len);
            for (sorted, 0..) |c, i| items[i] = .{ .drop = liquid.Drop.of(c) };
            return .{ .array = items };
        }
        if (eql(u8, key, "documents")) {
            self.markSiteWide();
            var list = std.ArrayList(*Document).empty;
            for (self.collections.items) |c| try list.appendSlice(allocator, c.docs.items);
            return try docsValue(allocator, list.items);
        }
        if (eql(u8, key, "tags") or eql(u8, key, "categories")) {
            self.markSiteWide();
            return try self.postsBy(allocator, key);
        }
        if (eql(u8, key, "data")) return self.config.get("data") orelse Value{ .object = Value.Object.init(allocator) };
        if (!eql(u8, key, "posts")) {
            if (self.collection(key)) |c| {
                self.markSiteWide();
                return try docsValue(allocator, c.docs.items);
            }
        }
        return self.config.get(key);
    }

    /// `site.tags` / `site.categories`: name => posts, newest first.
    fn postsBy(self: *Site, allocator: Allocator, attr: []const u8) !Value {
        var obj = Value.Object.init(allocator);
        var lists = std.StringArrayHashMapUnmanaged(std.ArrayList(*Document)).empty;
        for (self.collection("posts").?.docs.items) |d| {
            const v = d.data.get(attr) orelse continue;
            if (v != .array) continue;
            for (v.array) |t| {
                const name = try t.toString(allocator);
                const gop = try lists.getOrPut(allocator, name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, d);
            }
        }
        var it = lists.iterator();
        while (it.next()) |e| {
            const docs = e.value_ptr.items;
            std.mem.reverse(*Document, docs);
            try obj.put(e.key_ptr.*, try docsValue(allocator, docs));
        }
        return .{ .object = obj };
    }

    /// Bytes a plugin computed under `key` in the previous build (when
    /// serving), to reuse instead of computing them again. `key` should
    /// hash everything the bytes depend on.
    pub fn cachedBlob(self: *Site, key: u64) ?[]const u8 {
        const c = self.cache orelse return null;
        return c.blobs.get(key);
    }

    /// Keep bytes a plugin computed for the next build's `cachedBlob`. Only
    /// what each build keeps is carried over.
    pub fn keepBlob(self: *Site, key: u64, bytes: []const u8) !void {
        try self.blobs.put(self.arena, key, bytes);
    }

    /// The static file served at a URL path ("/css/a.css"), if any.
    pub fn staticFileAt(self: *const Site, url_path: []const u8) ?*StaticFile {
        for (self.static_files.items) |f| if (std.mem.eql(u8, f.dest_path, url_path)) return f;
        for (self.collections.items) |c| {
            if (!c.writes()) continue;
            for (c.files.items) |f| if (std.mem.eql(u8, f.dest_path, url_path)) return f;
        }
        return null;
    }

    /// A hash of the content of the static file served at `url_path`, or
    /// null when there is none. Computed once per build.
    pub fn assetHash(self: *Site, url_path: []const u8) !?u64 {
        if (self.asset_hashes.get(url_path)) |h| return h;
        const bytes = try self.assetBytes(std.heap.page_allocator, url_path) orelse return null;
        std.heap.page_allocator.free(bytes);
        return self.asset_hashes.get(url_path).?;
    }

    /// The content of the static file served at `url_path`, owned by `gpa`,
    /// or null when there is none. Also notes its hash for `assetHash`.
    pub fn assetBytes(self: *Site, gpa: Allocator, url_path: []const u8) !?[]u8 {
        const f = self.staticFileAt(url_path) orelse {
            try self.asset_hashes.put(self.arena, try self.arena.dupe(u8, url_path), null);
            return null;
        };
        const path = try std.fs.path.join(self.arena, &.{ self.source, f.relative_path });
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, gpa, .limited(1 << 30)) catch |err|
            return self.fail("could not read {s}: {s}", .{ path, @errorName(err) });
        if (!self.asset_hashes.contains(url_path)) {
            try self.asset_hashes.put(self.arena, try self.arena.dupe(u8, url_path), incremental.hash(bytes));
        }
        return bytes;
    }

    pub fn collection(self: *const Site, label: []const u8) ?*Collection {
        for (self.collections.items) |c| if (std.mem.eql(u8, c.label, label)) return c;
        return null;
    }

    // ---------------------------------------------------------------- writing

    /// Write every output to the destination, which is emptied first (except
    /// `keep_files`). In an incremental build, files whose content didn't
    /// change are left alone and files no longer produced are removed instead.
    pub fn write(self: *Site) !void {
        const a = self.arena;
        const cwd = std.Io.Dir.cwd();
        if (self.cache == null) try self.cleanDestination();
        try cwd.createDirPath(self.io, self.dest);
        for (self.collections.items) |c| {
            if (!c.writes()) continue;
            for (c.docs.items) |doc| try self.writeOutput(try doc.destPath(a), doc.output orelse "");
            for (c.files.items) |f| try self.copyStatic(f);
        }
        for (self.pages.items) |doc| try self.writeOutput(try doc.destPath(a), doc.output orelse "");
        for (self.static_files.items) |f| try self.copyStatic(f);
        for (self.extra_files.items) |f| try self.writeOutput(f.path, f.content);
        if (self.cache) |c| self.removeStale(c);
        for (self.plugins.items) |p| if (p.post_write) |f| try f(self);
    }

    fn destExists(self: *Site, path: []const u8) bool {
        std.Io.Dir.cwd().access(self.io, path, .{}) catch return false;
        return true;
    }

    /// Remove the files the previous build wrote that this one didn't.
    fn removeStale(self: *Site, cache: *const incremental.Cache) void {
        const cwd = std.Io.Dir.cwd();
        inline for (.{ "outputs", "statics" }) |field| {
            var it = @field(cache, field).keyIterator();
            while (it.next()) |k| {
                if (self.written.contains(k.*) or self.copied.contains(k.*)) continue;
                const path = std.fs.path.join(self.arena, &.{ self.dest, k.* }) catch continue;
                self.log("Removing: {s}", .{path});
                cwd.deleteFile(self.io, path) catch continue;
                // And the directories it leaves empty.
                var dir = std.fs.path.dirname(path);
                while (dir) |d| : (dir = std.fs.path.dirname(d)) {
                    if (d.len <= self.dest.len) break;
                    cwd.deleteDir(self.io, d) catch break;
                }
            }
        }
    }

    fn cleanDestination(self: *Site) !void {
        const cwd = std.Io.Dir.cwd();
        const src_real = cwd.realPathFileAlloc(self.io, self.source, self.arena) catch return;
        if (cwd.realPathFileAlloc(self.io, self.dest, self.arena)) |dest_real| {
            if (std.mem.eql(u8, src_real, dest_real) or std.mem.startsWith(u8, src_real, dest_real)) {
                return self.fail("the destination must not contain the source", .{});
            }
        } else |_| return;
        var dir = cwd.openDir(self.io, self.dest, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var names = std.ArrayList([]const u8).empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| try names.append(self.arena, try self.arena.dupe(u8, entry.name));
        const keep = self.config.get("keep_files");
        outer: for (names.items) |n| {
            if (keep) |k| if (k == .array) for (k.array) |v| if (v == .string and std.mem.eql(u8, v.string, n)) continue :outer;
            try dir.deleteTree(self.io, n);
        }
    }

    pub fn writeOutput(self: *Site, rel: []const u8, content: []const u8) !void {
        const path = try std.fs.path.join(self.arena, &.{ self.dest, rel });
        const cwd = std.Io.Dir.cwd();
        const key = std.mem.trimStart(u8, rel, "/");
        const h = incremental.hash(content);
        try self.written.put(self.arena, key, h);
        if (self.cache) |c| if (c.outputs.get(key)) |before| if (before == h and self.destExists(path)) return;
        if (std.fs.path.dirname(path)) |d| try cwd.createDirPath(self.io, d);
        self.log("Writing: {s}", .{path});
        cwd.writeFile(self.io, .{ .sub_path = path, .data = content }) catch |err|
            return self.fail("could not write {s}: {s}", .{ path, @errorName(err) });
    }

    fn copyStatic(self: *Site, f: *StaticFile) !void {
        const src = try std.fs.path.join(self.arena, &.{ self.source, f.relative_path });
        const rel = try util.unescapePath(self.arena, f.dest_path);
        const dst = try std.fs.path.join(self.arena, &.{ self.dest, rel });
        const cwd = std.Io.Dir.cwd();
        const key = std.mem.trimStart(u8, rel, "/");
        const stat = cwd.statFile(self.io, src, .{}) catch |err|
            return self.fail("could not read {s}: {s}", .{ src, @errorName(err) });
        const stamp: incremental.FileStamp = .{ .size = stat.size, .mtime = stat.mtime.nanoseconds };
        try self.copied.put(self.arena, key, stamp);
        if (self.cache) |c| if (c.statics.get(key)) |before| if (std.meta.eql(before, stamp) and self.destExists(dst)) return;
        if (std.fs.path.dirname(dst)) |d| try cwd.createDirPath(self.io, d);
        cwd.copyFile(src, cwd, dst, self.io, .{}) catch |err|
            return self.fail("could not copy {s}: {s}", .{ src, @errorName(err) });
    }

    /// Read, render and write the site, warning about broken links (unless
    /// `check_links: false` is in the config).
    pub fn build(self: *Site) !void {
        try self.read();
        try self.render();
        if (if (self.config.get("check_links")) |v| v.isTruthy() else true) {
            _ = links.report(self, try links.check(self));
        }
        try self.write();
    }
};

// -------------------------------------------------------------------- helpers

fn replaceAll(a: Allocator, s: []const u8, needle: []const u8, repl: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, s, needle, repl);
}

/// Jekyll's `Utils.add_permalink_suffix`.
fn addPermalinkSuffix(a: Allocator, template: []const u8, style: []const u8) ![]const u8 {
    if (std.mem.eql(u8, style, "pretty")) return std.fmt.allocPrint(a, "{s}/", .{template});
    if (std.mem.eql(u8, style, "date") or std.mem.eql(u8, style, "ordinal") or std.mem.eql(u8, style, "none")) return std.fmt.allocPrint(a, "{s}:output_ext", .{template});
    var t = template;
    if (std.mem.endsWith(u8, style, "/")) t = try std.fmt.allocPrint(a, "{s}/", .{t});
    if (std.mem.endsWith(u8, style, ":output_ext")) t = try std.fmt.allocPrint(a, "{s}:output_ext", .{t});
    return t;
}

/// Jekyll's permalink styles.
fn styleToPermalink(style: []const u8) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, style, "pretty")) return "/:categories/:year/:month/:day/:title/";
    if (eql(u8, style, "none")) return "/:categories/:title:output_ext";
    if (eql(u8, style, "date")) return "/:categories/:year/:month/:day/:title:output_ext";
    if (eql(u8, style, "ordinal")) return "/:categories/:year/:y_day/:title:output_ext";
    if (eql(u8, style, "weekdate")) return "/:categories/:year/W:week/:short_day/:title:output_ext";
    return style;
}

/// `YYYY-MM-DD-slug.ext` file names.
fn dateFromFilename(name: []const u8) ?struct { date: []const u8, slug: []const u8 } {
    // (\d{2,4}-\d{1,2}-\d{1,2})-([^/]*)(\.[^.]+)$
    var i: usize = 0;
    const digits = struct {
        fn run(s: []const u8, pos: *usize, min: usize, max: usize) bool {
            const start = pos.*;
            while (pos.* < s.len and std.ascii.isDigit(s[pos.*]) and pos.* - start < max) pos.* += 1;
            return pos.* - start >= min;
        }
    }.run;
    if (!digits(name, &i, 2, 4)) return null;
    if (i >= name.len or name[i] != '-') return null;
    i += 1;
    if (!digits(name, &i, 1, 2)) return null;
    if (i >= name.len or name[i] != '-') return null;
    i += 1;
    if (!digits(name, &i, 1, 2)) return null;
    if (i >= name.len or name[i] != '-') return null;
    const date = name[0..i];
    const rest = name[i + 1 ..];
    const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse return null;
    if (dot + 1 >= rest.len) return null;
    return .{ .date = date, .slug = rest[0..dot] };
}

fn pluralized(data: Value.Object, singular: []const u8, plural: []const u8) ?Value {
    if (data.get(singular)) |v| return v;
    if (data.get(plural)) |v| {
        return switch (v) {
            .string => v,
            .array => v,
            else => null,
        };
    }
    return null;
}

fn appendArray(a: Allocator, list: *std.ArrayList(Value), v: Value) !void {
    switch (v) {
        .nil => {},
        .array => |arr| for (arr) |x| try appendArray(a, list, x),
        .string => |s| {
            var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
            while (it.next()) |w| try list.append(a, .{ .string = w });
        },
        else => try list.append(a, .{ .string = try v.toString(a) }),
    }
}

fn uniqStrings(a: Allocator, items: []const Value) ![]const Value {
    var out = std.ArrayList(Value).empty;
    outer: for (items) |v| {
        for (out.items) |o| if (o.equals(v)) continue :outer;
        try out.append(a, v);
    }
    return out.items;
}

/// Merge `src` into `dst`, recursing into nested objects.
pub fn deepMerge(a: Allocator, dst: *Value.Object, src: Value.Object) !void {
    var it = src.iterator();
    while (it.next()) |e| {
        if (dst.get(e.key_ptr.*)) |existing| {
            if (existing == .object and e.value_ptr.* == .object) {
                var merged = Value.Object.init(a);
                var eit = existing.object.iterator();
                while (eit.next()) |x| try merged.put(x.key_ptr.*, x.value_ptr.*);
                try deepMerge(a, &merged, e.value_ptr.object);
                try dst.put(e.key_ptr.*, .{ .object = merged });
                continue;
            }
        }
        try dst.put(e.key_ptr.*, e.value_ptr.*);
    }
}

/// Jekyll's `Excerpt#extract_excerpt`: the content up to the separator, with
/// link reference definitions used by it appended.
fn extractExcerpt(a: Allocator, content: []const u8, sep: []const u8) ![]const u8 {
    const idx = std.mem.indexOf(u8, content, sep) orelse return content;
    var head = content[0..idx];
    const tail = content[idx + sep.len ..];
    if (tail.len == 0) return head;
    // Link reference definitions: ^ {0,3}(\[[^\]]+\])(:.+)$
    var defs = std.ArrayList([]const u8).empty;
    var lines = std.mem.splitScalar(u8, tail, '\n');
    while (lines.next()) |line| {
        var i: usize = 0;
        while (i < 3 and i < line.len and line[i] == ' ') i += 1;
        if (i >= line.len or line[i] != '[') continue;
        const close = std.mem.indexOfScalarPos(u8, line, i, ']') orelse continue;
        if (close == i + 1) continue;
        if (close + 2 > line.len or line[close + 1] != ':' or close + 2 == line.len) continue;
        const label = line[i .. close + 1];
        if (std.mem.indexOf(u8, head, label) != null) try defs.append(a, line[i..]);
    }
    if (defs.items.len == 0) return head;
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(a, head);
    try out.appendSlice(a, "\n\n");
    for (defs.items, 0..) |d, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, d);
    }
    head = out.items;
    return head;
}

test "front matter" {
    const r = Site.splitFrontMatter("---\ntitle: x\n---\nbody\n").?;
    try std.testing.expectEqualStrings("title: x\n", r.yaml);
    try std.testing.expectEqualStrings("body\n", r.content);
    try std.testing.expect(Site.splitFrontMatter("no front matter") == null);
}

test "date from filename" {
    const m = dateFromFilename("2023-06-11-full-stack.md").?;
    try std.testing.expectEqualStrings("2023-06-11", m.date);
    try std.testing.expectEqualStrings("full-stack", m.slug);
    try std.testing.expect(dateFromFilename("about.md") == null);
}
