//! Incremental rebuilds for `hyde serve`: what one build leaves for the next,
//! so the next renders only the documents that may have changed and writes
//! only the files whose content did.
//!
//! A document's previous output is reused unless its source file changed,
//! a layout it was rendered with changed, or it read site-wide lists
//! (`site.posts`, `site.pages`, a collection, `page.next`, ...) and any
//! document or static file was added, removed or changed, or a static file
//! it fingerprinted with `asset_url` changed content. Pages that plugins
//! generate are always rendered. A change to the configuration renders
//! everything again (but still writes only the files that changed).
//! `site.time` is not tracked: reused pages keep the time they were built at.
const std = @import("std");
const site_mod = @import("site.zig");
const Site = site_mod.Site;
const Document = site_mod.Document;
const Allocator = std.mem.Allocator;

/// What a document's rendering depended on, beyond its own source.
pub const Deps = struct {
    /// The layouts it was placed in (also ones it asked for that didn't exist).
    layouts: std.ArrayList([]const u8) = .empty,
    /// Whether it read lists of the site's documents or files.
    site_wide: bool = false,
    /// The static files it fingerprinted (`asset_url`), with their hashes.
    assets: std.ArrayList(Asset) = .empty,

    pub fn addLayout(self: *Deps, a: Allocator, name: []const u8) !void {
        for (self.layouts.items) |l| if (std.mem.eql(u8, l, name)) return;
        try self.layouts.append(a, name);
    }

    pub fn addAsset(self: *Deps, a: Allocator, path: []const u8, h: u64) !void {
        for (self.assets.items) |x| if (std.mem.eql(u8, x.path, path)) return;
        try self.assets.append(a, .{ .path = try a.dupe(u8, path), .hash = h });
    }
};

/// A static file's URL path and content hash.
pub const Asset = struct { path: []const u8, hash: u64 };

pub fn hash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

const Entry = struct {
    source_hash: u64,
    site_wide: bool,
    layouts: []const []const u8,
    assets: []const Asset,
    content: []const u8,
    output: ?[]const u8,
    /// The rendered excerpt, when it was rendered.
    excerpt_content: ?[]const u8,
    excerpt_output: ?[]const u8,
};

/// A source file copied to the destination: its size and modification time.
pub const FileStamp = struct { size: u64, mtime: i96 };

pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    config_hash: u64,
    /// Layout name → hash of its file.
    layouts: std.StringHashMapUnmanaged(u64) = .empty,
    /// Documents and pages read from files, by source path.
    docs: std.StringHashMapUnmanaged(Entry) = .empty,
    /// The paths of the static files, hashed together.
    static_list_hash: u64 = 0,
    /// Every file written, by path under the destination → content hash.
    outputs: std.StringHashMapUnmanaged(u64) = .empty,
    /// Every static file copied, by path under the destination.
    statics: std.StringHashMapUnmanaged(FileStamp) = .empty,
    /// What plugins kept (`Site.keepBlob`), by key.
    blobs: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,

    pub fn deinit(self: *Cache, gpa: Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Record a site after it was built.
    pub fn fromSite(gpa: Allocator, site: *Site) !*Cache {
        const cache = try gpa.create(Cache);
        cache.* = .{ .arena = .init(std.heap.page_allocator), .config_hash = site.config_hash };
        errdefer cache.deinit(gpa);
        const a = cache.arena.allocator();
        var lit = site.layouts.iterator();
        while (lit.next()) |e| try cache.layouts.put(a, try a.dupe(u8, e.key_ptr.*), e.value_ptr.*.source_hash);
        for (site.collections.items) |c| for (c.docs.items) |doc| try cache.addDoc(doc);
        for (site.pages.items) |doc| try cache.addDoc(doc);
        cache.static_list_hash = staticListHash(site);
        var oit = site.written.iterator();
        while (oit.next()) |e| try cache.outputs.put(a, try a.dupe(u8, e.key_ptr.*), e.value_ptr.*);
        var sit = site.copied.iterator();
        while (sit.next()) |e| try cache.statics.put(a, try a.dupe(u8, e.key_ptr.*), e.value_ptr.*);
        var bit = site.blobs.iterator();
        while (bit.next()) |e| try cache.blobs.put(a, e.key_ptr.*, try a.dupe(u8, e.value_ptr.*));
        return cache;
    }

    fn addDoc(self: *Cache, doc: *Document) !void {
        const a = self.arena.allocator();
        const source_hash = doc.source_hash orelse return;
        const deps = doc.deps orelse return;
        const layouts = try a.alloc([]const u8, deps.layouts.items.len);
        for (deps.layouts.items, 0..) |l, i| layouts[i] = try a.dupe(u8, l);
        const assets = try a.alloc(Asset, deps.assets.items.len);
        for (deps.assets.items, 0..) |x, i| assets[i] = .{ .path = try a.dupe(u8, x.path), .hash = x.hash };
        var entry: Entry = .{
            .source_hash = source_hash,
            .site_wide = deps.site_wide,
            .layouts = layouts,
            .assets = assets,
            .content = try a.dupe(u8, doc.content),
            .output = if (doc.output) |o| try a.dupe(u8, o) else null,
            .excerpt_content = null,
            .excerpt_output = null,
        };
        if (doc.excerpt) |ex| if (ex.output) |o| {
            entry.excerpt_content = try a.dupe(u8, ex.content);
            entry.excerpt_output = try a.dupe(u8, o);
        };
        try self.docs.put(a, try a.dupe(u8, doc.relative_path), entry);
    }
};

fn staticListHash(site: *Site) u64 {
    var h = std.hash.Wyhash.init(0);
    for (site.static_files.items) |f| {
        h.update(f.relative_path);
        h.update("\x00");
    }
    for (site.collections.items) |c| for (c.files.items) |f| {
        h.update(f.relative_path);
        h.update("\x00");
    };
    return h.final();
}

/// What changed since the cached build, worked out after reading the site.
pub const Changes = struct {
    /// Whether any document or page was added, removed or changed, or the
    /// set of static files did.
    content: bool = false,
    /// Layouts added, removed or changed.
    layouts: std.StringHashMapUnmanaged(void) = .empty,
    /// Documents rendered and reused, for the log.
    rendered: usize = 0,
    reused: usize = 0,

    pub fn compute(a: Allocator, cache: *const Cache, site: *Site) !Changes {
        var ch: Changes = .{};
        var lit = site.layouts.iterator();
        while (lit.next()) |e| {
            const before = cache.layouts.get(e.key_ptr.*);
            if (before == null or before.? != e.value_ptr.*.source_hash) try ch.layouts.put(a, e.key_ptr.*, {});
        }
        var cit = cache.layouts.iterator();
        while (cit.next()) |e| if (!site.layouts.contains(e.key_ptr.*)) try ch.layouts.put(a, e.key_ptr.*, {});

        var count: usize = 0;
        for (site.collections.items) |c| for (c.docs.items) |doc| {
            if (changedDoc(cache, doc)) ch.content = true;
            count += 1;
        };
        for (site.pages.items) |doc| {
            if (doc.source_hash == null) continue;
            if (changedDoc(cache, doc)) ch.content = true;
            count += 1;
        }
        if (count != cache.docs.count()) ch.content = true;
        if (staticListHash(site) != cache.static_list_hash) ch.content = true;
        return ch;
    }

    fn changedDoc(cache: *const Cache, doc: *Document) bool {
        const h = doc.source_hash orelse return true;
        const entry = cache.docs.get(doc.relative_path) orelse return true;
        return entry.source_hash != h;
    }

    /// Restore a document's previous rendering, if nothing it depends on
    /// changed. Returns whether it did.
    pub fn reuse(self: *Changes, cache: *const Cache, site: *Site, doc: *Document) !bool {
        const h = doc.source_hash orelse return false;
        const entry = cache.docs.get(doc.relative_path) orelse return false;
        if (entry.source_hash != h) return false;
        if (entry.site_wide and self.content) return false;
        for (entry.layouts) |l| if (self.layouts.contains(l)) return false;
        for (entry.assets) |x| {
            const now = try site.assetHash(x.path) orelse return false;
            if (now != x.hash) return false;
        }

        const a = site.arena;
        doc.content = try a.dupe(u8, entry.content);
        doc.output = if (entry.output) |o| try a.dupe(u8, o) else null;
        if (doc.excerpt) |ex| if (ex.output == null) if (entry.excerpt_output) |o| {
            ex.content = try a.dupe(u8, entry.excerpt_content.?);
            ex.output = try a.dupe(u8, o);
        };
        const deps = try a.create(Deps);
        deps.* = .{ .site_wide = entry.site_wide };
        for (entry.layouts) |l| try deps.layouts.append(a, try a.dupe(u8, l));
        for (entry.assets) |x| try deps.addAsset(a, x.path, x.hash);
        doc.deps = deps;
        self.reused += 1;
        return true;
    }
};

test "asset_url fingerprints a file and re-renders the pages using it when it changes" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const src = try std.fs.path.join(t.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer t.allocator.free(src);
    try tmp.dir.createDirPath(io, "css");
    try tmp.dir.writeFile(io, .{ .sub_path = "css/a.css", .data = "a{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "---\n---\n{{ 'css/a.css' | asset_url }}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.html", .data = "---\n---\nplain" });

    var arena1 = std.heap.ArenaAllocator.init(t.allocator);
    defer arena1.deinit();
    const first = try Site.init(arena1.allocator(), io, &.{}, .{ .source = src, .time = 0 });
    try first.build();
    const before = try tmp.dir.readFileAlloc(io, "_site/index.html", t.allocator, .limited(1024));
    defer t.allocator.free(before);
    try t.expectEqualStrings("/css/a.css?v=", before[0..13]);
    try t.expectEqual(@as(usize, 21), before.len);

    const cache = try Cache.fromSite(t.allocator, first);
    defer cache.deinit(t.allocator);
    try tmp.dir.writeFile(io, .{ .sub_path = "css/a.css", .data = "b{}" });
    var arena2 = std.heap.ArenaAllocator.init(t.allocator);
    defer arena2.deinit();
    const second = try Site.init(arena2.allocator(), io, &.{}, .{ .source = src, .time = 0 });
    second.cache = cache;
    try second.build();
    // Only the page using the file is rendered again.
    try t.expectEqual(@as(usize, 1), second.changes.?.rendered);
    try t.expectEqual(@as(usize, 1), second.changes.?.reused);
    const after = try tmp.dir.readFileAlloc(io, "_site/index.html", t.allocator, .limited(1024));
    defer t.allocator.free(after);
    try t.expect(!std.mem.eql(u8, before, after));
}
