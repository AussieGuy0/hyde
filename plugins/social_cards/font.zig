//! TrueType fonts: reading glyph outlines and advances from a `.ttf`
//! (quadratic `glyf` outlines, as most `.ttf` files have; not CFF), and
//! rasterizing them with exact-area antialiasing.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{InvalidFont};

pub const Font = struct {
    data: []const u8,
    units_per_em: f32,
    ascender: f32,
    descender: f32,
    num_glyphs: u16,
    num_hmetrics: u16,
    loca_long: bool,
    cmap: usize,
    loca: usize,
    glyf: usize,
    hmtx: usize,

    pub fn init(data: []const u8) Error!Font {
        if (data.len < 12) return error.InvalidFont;
        const head = try table(data, "head");
        const hhea = try table(data, "hhea");
        const maxp = try table(data, "maxp");
        var f: Font = .{
            .data = data,
            .units_per_em = @floatFromInt(try readU16(data, head + 18)),
            .ascender = @floatFromInt(try readI16(data, hhea + 4)),
            .descender = @floatFromInt(try readI16(data, hhea + 6)),
            .num_glyphs = try readU16(data, maxp + 4),
            .num_hmetrics = try readU16(data, hhea + 34),
            .loca_long = try readI16(data, head + 50) != 0,
            .cmap = 0,
            .loca = try table(data, "loca"),
            .glyf = try table(data, "glyf"),
            .hmtx = try table(data, "hmtx"),
        };
        if (f.units_per_em == 0 or f.num_hmetrics == 0) return error.InvalidFont;
        f.cmap = try findCmap(data, try table(data, "cmap"));
        return f;
    }

    /// The glyph for a code point (0, the missing glyph, when it has none).
    pub fn glyphIndex(self: *const Font, cp: u21) u16 {
        return self.lookup(cp) catch 0;
    }

    pub fn hasGlyph(self: *const Font, cp: u21) bool {
        return self.glyphIndex(cp) != 0;
    }

    fn lookup(self: *const Font, cp: u21) Error!u16 {
        if (cp > 0xFFFF) return 0;
        const c: u16 = @intCast(cp);
        const d = self.data;
        const t = self.cmap;
        const seg_count = (try readU16(d, t + 6)) / 2;
        const ends = t + 14;
        const starts = ends + seg_count * 2 + 2;
        const deltas = starts + seg_count * 2;
        const ranges = deltas + seg_count * 2;
        // Binary search for the first segment whose end is >= c.
        var lo: usize = 0;
        var hi: usize = seg_count;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (try readU16(d, ends + mid * 2) < c) lo = mid + 1 else hi = mid;
        }
        if (lo == seg_count) return 0;
        const i = lo;
        const start = try readU16(d, starts + i * 2);
        if (c < start) return 0;
        const delta = try readU16(d, deltas + i * 2);
        const range_offset = try readU16(d, ranges + i * 2);
        if (range_offset == 0) return c +% delta;
        const at = ranges + i * 2 + range_offset + (c - start) * 2;
        const g = try readU16(d, at);
        return if (g == 0) 0 else g +% delta;
    }

    /// The horizontal advance of a glyph, in font units.
    pub fn advance(self: *const Font, glyph: u16) f32 {
        const i = @min(glyph, self.num_hmetrics - 1);
        return @floatFromInt(readU16(self.data, self.hmtx + @as(usize, i) * 4) catch 0);
    }

    fn glyphRange(self: *const Font, glyph: u16) Error!?[]const u8 {
        if (glyph >= self.num_glyphs) return null;
        const start, const end = if (self.loca_long) .{
            try readU32(self.data, self.loca + @as(usize, glyph) * 4),
            try readU32(self.data, self.loca + @as(usize, glyph) * 4 + 4),
        } else .{
            @as(u32, try readU16(self.data, self.loca + @as(usize, glyph) * 2)) * 2,
            @as(u32, try readU16(self.data, self.loca + @as(usize, glyph) * 2 + 2)) * 2,
        };
        if (end <= start) return null;
        const s = self.glyf + start;
        const e = self.glyf + end;
        if (e > self.data.len) return error.InvalidFont;
        return self.data[s..e];
    }

    /// Append the glyph's outline to `path`, transformed from font units by
    /// `m` (`x' = m[0]x + m[2]y + m[4]`, `y' = m[1]x + m[3]y + m[5]`).
    pub fn outline(self: *const Font, a: Allocator, glyph: u16, m: [6]f32, path: *Path) !void {
        return self.outlineDepth(a, glyph, m, path, 0);
    }

    fn outlineDepth(self: *const Font, a: Allocator, glyph: u16, m: [6]f32, path: *Path, depth: u8) !void {
        if (depth > 8) return error.InvalidFont;
        const g = try self.glyphRange(glyph) orelse return;
        if (g.len < 10) return error.InvalidFont;
        const contours = std.mem.readInt(i16, g[0..2], .big);
        if (contours >= 0) return simpleOutline(a, g, @intCast(contours), m, path);
        // A composite glyph: components placed by offsets and transforms.
        var p: usize = 10;
        while (true) {
            const flags = try readU16(g, p);
            const index = try readU16(g, p + 2);
            p += 4;
            var dx: f32 = 0;
            var dy: f32 = 0;
            if (flags & 0x1 != 0) {
                dx = @floatFromInt(try readI16(g, p));
                dy = @floatFromInt(try readI16(g, p + 2));
                p += 4;
            } else {
                if (p + 2 > g.len) return error.InvalidFont;
                dx = @floatFromInt(@as(i8, @bitCast(g[p])));
                dy = @floatFromInt(@as(i8, @bitCast(g[p + 1])));
                p += 2;
            }
            // Without ARGS_ARE_XY_VALUES the arguments are point numbers to
            // match, which is rare; such components are placed unmoved.
            if (flags & 0x2 == 0) {
                dx = 0;
                dy = 0;
            }
            var c: [4]f32 = .{ 1, 0, 0, 1 };
            if (flags & 0x8 != 0) {
                c[0] = try f2dot14(g, p);
                c[3] = c[0];
                p += 2;
            } else if (flags & 0x40 != 0) {
                c[0] = try f2dot14(g, p);
                c[3] = try f2dot14(g, p + 2);
                p += 4;
            } else if (flags & 0x80 != 0) {
                c = .{ try f2dot14(g, p), try f2dot14(g, p + 2), try f2dot14(g, p + 4), try f2dot14(g, p + 6) };
                p += 8;
            }
            // The component's transform, then the glyph's.
            const inner: [6]f32 = .{
                m[0] * c[0] + m[2] * c[1],
                m[1] * c[0] + m[3] * c[1],
                m[0] * c[2] + m[2] * c[3],
                m[1] * c[2] + m[3] * c[3],
                m[0] * dx + m[2] * dy + m[4],
                m[1] * dx + m[3] * dy + m[5],
            };
            try self.outlineDepth(a, index, inner, path, depth + 1);
            if (flags & 0x20 == 0) break;
        }
    }
};

const Point = struct { x: f32, y: f32 };

/// Line segments in pixel coordinates (y down), with curves flattened.
pub const Path = struct {
    lines: std.ArrayList([2]Point) = .empty,

    fn line(self: *Path, a: Allocator, p0: Point, p1: Point) !void {
        if (p0.y == p1.y) return;
        try self.lines.append(a, .{ p0, p1 });
    }

    fn quad(self: *Path, a: Allocator, p0: Point, p1: Point, p2: Point) !void {
        const ddx = p0.x - 2 * p1.x + p2.x;
        const ddy = p0.y - 2 * p1.y + p2.y;
        const dev = ddx * ddx + ddy * ddy;
        if (dev < 0.333) return self.line(a, p0, p2);
        const n: usize = @intFromFloat(@min(64, 1 + @floor(@sqrt(@sqrt(3 * dev)))));
        var prev = p0;
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            const p: Point = .{
                .x = u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
                .y = u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y,
            };
            try self.line(a, prev, p);
            prev = p;
        }
    }
};

fn simpleOutline(a: Allocator, g: []const u8, contours: usize, m: [6]f32, path: *Path) !void {
    if (contours == 0) return;
    var p: usize = 10;
    const ends_at = p;
    p += contours * 2;
    const n_points = @as(usize, try readU16(g, ends_at + (contours - 1) * 2)) + 1;
    const instructions = try readU16(g, p);
    p += 2 + instructions;
    const flags = try a.alloc(u8, n_points);
    defer a.free(flags);
    const points = try a.alloc(Point, n_points);
    defer a.free(points);
    // Flags, with repeats.
    var i: usize = 0;
    while (i < n_points) {
        if (p >= g.len) return error.InvalidFont;
        const f = g[p];
        p += 1;
        flags[i] = f;
        i += 1;
        if (f & 0x8 != 0) {
            if (p >= g.len) return error.InvalidFont;
            var repeat = g[p];
            p += 1;
            while (repeat > 0 and i < n_points) : (repeat -= 1) {
                flags[i] = f;
                i += 1;
            }
        }
    }
    // Coordinates, as deltas: x then y.
    inline for (.{ .{ 0x2, 0x10 }, .{ 0x4, 0x20 } }, 0..) |bits, axis| {
        var v: i32 = 0;
        for (flags, 0..) |f, k| {
            if (f & bits[0] != 0) {
                if (p >= g.len) return error.InvalidFont;
                const d: i32 = g[p];
                p += 1;
                v += if (f & bits[1] != 0) d else -d;
            } else if (f & bits[1] == 0) {
                v += try readI16(g, p);
                p += 2;
            }
            if (axis == 0) points[k].x = @floatFromInt(v) else points[k].y = @floatFromInt(v);
        }
    }
    for (points) |*pt| {
        const x = pt.x;
        const y = pt.y;
        pt.* = .{ .x = m[0] * x + m[2] * y + m[4], .y = m[1] * x + m[3] * y + m[5] };
    }
    var start: usize = 0;
    for (0..contours) |c| {
        const end = @as(usize, try readU16(g, ends_at + c * 2)) + 1;
        if (end <= start or end > n_points) return error.InvalidFont;
        try contour(a, points[start..end], flags[start..end], path);
        start = end;
    }
}

/// A closed contour of on- and off-curve points; consecutive off-curve
/// points have an implied on-curve point midway.
fn contour(a: Allocator, pts: []const Point, flags: []const u8, path: *Path) !void {
    const n = pts.len;
    if (n < 2) return;
    const on = struct {
        fn f(fl: []const u8, k: usize) bool {
            return fl[k] & 1 != 0;
        }
    }.f;
    const mid = struct {
        fn f(p: Point, q: Point) Point {
            return .{ .x = (p.x + q.x) / 2, .y = (p.y + q.y) / 2 };
        }
    }.f;
    // Start at an on-curve point (or the midpoint of the first two).
    var first: usize = 0;
    while (first < n and !on(flags, first)) first += 1;
    const start: Point = if (first < n) pts[first] else mid(pts[0], pts[1]);
    if (first == n) first = 0;
    var cur = start;
    var ctrl: ?Point = null;
    for (1..n + 1) |k| {
        const idx = (first + k) % n;
        const p = pts[idx];
        if (on(flags, idx)) {
            if (ctrl) |c| try path.quad(a, cur, c, p) else try path.line(a, cur, p);
            cur = p;
            ctrl = null;
        } else if (ctrl) |c| {
            const mp = mid(c, p);
            try path.quad(a, cur, c, mp);
            cur = mp;
            ctrl = p;
        } else ctrl = p;
    }
    if (ctrl) |c| try path.quad(a, cur, c, start) else try path.line(a, cur, start);
}

/// Coverage (0..1) of a `width` x `height` area, filled with paths.
pub const Canvas = struct {
    width: usize,
    height: usize,
    acc: []f32,

    pub fn init(a: Allocator, width: usize, height: usize) !Canvas {
        const acc = try a.alloc(f32, width * height + 4);
        @memset(acc, 0);
        return .{ .width = width, .height = height, .acc = acc };
    }

    pub fn deinit(self: *Canvas, a: Allocator) void {
        a.free(self.acc);
    }

    /// Add a path's signed area. Points outside the canvas are clamped to
    /// its edges.
    pub fn fill(self: *Canvas, path: *const Path) void {
        const w: f32 = @floatFromInt(self.width);
        const h: f32 = @floatFromInt(self.height);
        for (path.lines.items) |l| {
            var p0 = l[0];
            var p1 = l[1];
            p0.x = std.math.clamp(p0.x, 0, w - 1.001);
            p1.x = std.math.clamp(p1.x, 0, w - 1.001);
            p0.y = std.math.clamp(p0.y, 0, h);
            p1.y = std.math.clamp(p1.y, 0, h);
            self.line(p0, p1);
        }
    }

    // The accumulation rasterizer of font-rs (Raph Levien): each line adds
    // the area it covers to the left of it in each cell, as differences,
    // and a running sum over each row gives the coverage.
    fn line(self: *Canvas, a0: Point, b0: Point) void {
        if (a0.y == b0.y) return;
        const dir: f32, const p0: Point, const p1: Point = if (a0.y < b0.y) .{ 1, a0, b0 } else .{ -1, b0, a0 };
        const dxdy = (p1.x - p0.x) / (p1.y - p0.y);
        var x = p0.x;
        const y_start: usize = @intFromFloat(@floor(p0.y));
        const y_end: usize = @min(self.height, @as(usize, @intFromFloat(@ceil(p1.y))));
        var y = y_start;
        while (y < y_end) : (y += 1) {
            const fy: f32 = @floatFromInt(y);
            const row = y * self.width;
            const dy = @min(fy + 1, p1.y) - @max(fy, p0.y);
            const xnext = x + dxdy * dy;
            const d = dy * dir;
            const x0 = @min(x, xnext);
            const x1 = @max(x, xnext);
            const x0floor = @floor(x0);
            const x0i: usize = @intFromFloat(x0floor);
            const x1ceil = @ceil(x1);
            const x1i: usize = @intFromFloat(x1ceil);
            const acc = self.acc;
            if (x1i <= x0i + 1) {
                const xmf = 0.5 * (x + xnext) - x0floor;
                acc[row + x0i] += d - d * xmf;
                acc[row + x0i + 1] += d * xmf;
            } else {
                const s = 1 / (x1 - x0);
                const x0f = x0 - x0floor;
                const a0f = 0.5 * s * (1 - x0f) * (1 - x0f);
                const x1f = x1 - x1ceil + 1;
                const am = 0.5 * s * x1f * x1f;
                acc[row + x0i] += d * a0f;
                if (x1i == x0i + 2) {
                    acc[row + x0i + 1] += d * (1 - a0f - am);
                } else {
                    const a1 = s * (1.5 - x0f);
                    acc[row + x0i + 1] += d * (a1 - a0f);
                    var xi = x0i + 2;
                    while (xi < x1i - 1) : (xi += 1) acc[row + xi] += d * s;
                    const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                    acc[row + x1i - 1] += d * (1 - a2 - am);
                }
                acc[row + x1i] += d * am;
            }
            x = xnext;
        }
    }

    /// The coverage of each pixel, row by row (consumes the accumulation).
    pub fn coverage(self: *Canvas) []f32 {
        var sum: f32 = 0;
        for (self.acc[0 .. self.width * self.height]) |*v| {
            sum += v.*;
            v.* = @min(1, @abs(sum));
        }
        return self.acc[0 .. self.width * self.height];
    }
};

// ------------------------------------------------------------------ reading

fn readU16(d: []const u8, at: usize) Error!u16 {
    if (at + 2 > d.len) return error.InvalidFont;
    return std.mem.readInt(u16, d[at..][0..2], .big);
}

fn readI16(d: []const u8, at: usize) Error!i16 {
    return @bitCast(try readU16(d, at));
}

fn readU32(d: []const u8, at: usize) Error!u32 {
    if (at + 4 > d.len) return error.InvalidFont;
    return std.mem.readInt(u32, d[at..][0..4], .big);
}

fn f2dot14(d: []const u8, at: usize) Error!f32 {
    return @as(f32, @floatFromInt(try readI16(d, at))) / 16384.0;
}

/// The offset of a table, from the table directory.
fn table(d: []const u8, tag: *const [4]u8) Error!usize {
    const n = try readU16(d, 4);
    for (0..n) |i| {
        const rec = 12 + i * 16;
        if (rec + 16 > d.len) return error.InvalidFont;
        if (std.mem.eql(u8, d[rec..][0..4], tag)) {
            const off = try readU32(d, rec + 8);
            if (off >= d.len) return error.InvalidFont;
            return off;
        }
    }
    return error.InvalidFont;
}

/// A Unicode BMP (format 4) cmap subtable.
fn findCmap(d: []const u8, cmap: usize) Error!usize {
    const n = try readU16(d, cmap + 2);
    for (0..n) |i| {
        const rec = cmap + 4 + i * 8;
        const platform = try readU16(d, rec);
        const encoding = try readU16(d, rec + 2);
        const sub = cmap + try readU32(d, rec + 4);
        const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
        if (unicode and try readU16(d, sub) == 4) return sub;
    }
    return error.InvalidFont;
}

test "reads glyphs and advances" {
    const f = try Font.init(@embedFile("NotoSans-Bold.ttf"));
    try std.testing.expectEqual(@as(f32, 1000), f.units_per_em);
    const a_glyph = f.glyphIndex('A');
    try std.testing.expect(a_glyph != 0);
    try std.testing.expect(f.advance(a_glyph) > 500);
    try std.testing.expectEqual(@as(u16, 0), f.glyphIndex(0x4E00));
}

test "rasterizes a glyph" {
    const a = std.testing.allocator;
    const f = try Font.init(@embedFile("NotoSans-Bold.ttf"));
    var path: Path = .{};
    defer path.lines.deinit(a);
    // 'I' at 100px: scale and flip y, baseline at y = 100.
    const s: f32 = 100 / f.units_per_em;
    try f.outline(a, f.glyphIndex('I'), .{ s, 0, 0, -s, 10, 100 }, &path);
    var canvas = try Canvas.init(a, 80, 120);
    defer canvas.deinit(a);
    canvas.fill(&path);
    const cov = canvas.coverage();
    // Solid in the stem's middle, empty above the cap height and at the far right.
    try std.testing.expect(cov[60 * 80 + 30] > 0.99);
    try std.testing.expect(cov[5 * 80 + 30] < 0.01);
    try std.testing.expect(cov[60 * 80 + 75] < 0.01);
}
