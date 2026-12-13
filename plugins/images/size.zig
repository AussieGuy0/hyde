//! An image's size in pixels, read from its header: PNG, JPEG (with its
//! EXIF orientation), GIF, WebP, AVIF, ICO and SVG (only when its root
//! element has absolute `width` and `height`).
const std = @import("std");

pub const Size = struct { width: u32, height: u32 };

/// The image's displayed size, or null when the format isn't one of the
/// above or the header is malformed.
pub fn of(bytes: []const u8) ?Size {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return png(bytes);
    if (std.mem.startsWith(u8, bytes, "\xff\xd8")) return jpeg(bytes);
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return gif(bytes);
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return webp(bytes);
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[4..8], "ftyp")) return avif(bytes);
    if (std.mem.startsWith(u8, bytes, "\x00\x00\x01\x00")) return ico(bytes);
    return svg(bytes);
}

fn be16(b: []const u8, i: usize) ?u16 {
    if (i + 2 > b.len) return null;
    return std.mem.readInt(u16, b[i..][0..2], .big);
}

fn be32(b: []const u8, i: usize) ?u32 {
    if (i + 4 > b.len) return null;
    return std.mem.readInt(u32, b[i..][0..4], .big);
}

fn le16(b: []const u8, i: usize) ?u16 {
    if (i + 2 > b.len) return null;
    return std.mem.readInt(u16, b[i..][0..2], .little);
}

fn le24(b: []const u8, i: usize) ?u32 {
    if (i + 3 > b.len) return null;
    return @as(u32, b[i]) | @as(u32, b[i + 1]) << 8 | @as(u32, b[i + 2]) << 16;
}

fn nonzero(w: u32, h: u32) ?Size {
    if (w == 0 or h == 0) return null;
    return .{ .width = w, .height = h };
}

fn png(b: []const u8) ?Size {
    if (b.len < 24 or !std.mem.eql(u8, b[12..16], "IHDR")) return null;
    return nonzero(be32(b, 16).?, be32(b, 20).?);
}

fn gif(b: []const u8) ?Size {
    return nonzero(le16(b, 6) orelse return null, le16(b, 8) orelse return null);
}

fn jpeg(b: []const u8) ?Size {
    var i: usize = 2;
    var orientation: u16 = 1;
    while (i < b.len) {
        if (b[i] != 0xff) return null;
        while (i < b.len and b[i] == 0xff) i += 1;
        if (i >= b.len) return null;
        const marker = b[i];
        i += 1;
        // Markers without a length.
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd8)) continue;
        // The image data starts (or ends) before a frame header: give up.
        if (marker == 0xd9 or marker == 0xda) return null;
        const len = be16(b, i) orelse return null;
        if (len < 2 or i + len > b.len) return null;
        const seg = b[i + 2 .. i + len];
        if (marker == 0xe1 and std.mem.startsWith(u8, seg, "Exif\x00\x00")) {
            orientation = exifOrientation(seg[6..]) orelse orientation;
        }
        // SOF0-SOF15, except DHT (C4), JPG (C8) and DAC (CC).
        if (marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
            const h = be16(seg, 1) orelse return null;
            const w = be16(seg, 3) orelse return null;
            // Orientations 5-8 turn the image a quarter turn.
            if (orientation >= 5 and orientation <= 8) return nonzero(h, w);
            return nonzero(w, h);
        }
        i += len;
    }
    return null;
}

/// The Orientation tag (0x0112) of IFD0 in a TIFF structure.
fn exifOrientation(t: []const u8) ?u16 {
    if (t.len < 8) return null;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, t[0..2], "II")) .little else if (std.mem.eql(u8, t[0..2], "MM")) .big else return null;
    const r16 = struct {
        fn f(s: []const u8, i: usize, e: std.builtin.Endian) ?u16 {
            if (i + 2 > s.len) return null;
            return std.mem.readInt(u16, s[i..][0..2], e);
        }
    }.f;
    const ifd = std.mem.readInt(u32, t[4..8], endian);
    const count = r16(t, ifd, endian) orelse return null;
    var k: usize = 0;
    while (k < count) : (k += 1) {
        const e = ifd + 2 + k * 12;
        const tag = r16(t, e, endian) orelse return null;
        if (tag == 0x0112) return r16(t, e + 8, endian);
    }
    return null;
}

fn webp(b: []const u8) ?Size {
    if (b.len < 30) return null;
    const chunk = b[12..16];
    if (std.mem.eql(u8, chunk, "VP8X")) {
        return nonzero(le24(b, 24).? + 1, le24(b, 27).? + 1);
    }
    if (std.mem.eql(u8, chunk, "VP8L")) {
        if (b[20] != 0x2f) return null;
        const bits = std.mem.readInt(u32, b[21..25], .little);
        return nonzero((bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1);
    }
    if (std.mem.eql(u8, chunk, "VP8 ")) {
        if (!std.mem.eql(u8, b[23..26], "\x9d\x01\x2a")) return null;
        return nonzero(le16(b, 26).? & 0x3fff, le16(b, 28).? & 0x3fff);
    }
    return null;
}

/// AVIF (and HEIF): the largest `ispe` property, turned by `irot`.
fn avif(b: []const u8) ?Size {
    var found: ?Size = null;
    var quarter_turn = false;
    walkBoxes(b, 0, b.len, 0, &found, &quarter_turn);
    const s = found orelse return null;
    return if (quarter_turn) .{ .width = s.height, .height = s.width } else s;
}

fn walkBoxes(b: []const u8, start: usize, end: usize, depth: u8, found: *?Size, quarter_turn: *bool) void {
    if (depth > 4) return;
    var i = start;
    while (i + 8 <= end) {
        var size: u64 = be32(b, i).?;
        const kind = b[i + 4 .. i + 8];
        var header: usize = 8;
        if (size == 1) {
            if (i + 16 > end) return;
            size = std.mem.readInt(u64, b[i + 8 ..][0..8], .big);
            header = 16;
        } else if (size == 0) size = end - i;
        if (size < header or i + size > end) return;
        const box_end: usize = i + @as(usize, @intCast(size));
        const body = i + header;
        if (std.mem.eql(u8, kind, "meta")) {
            // A full box: version and flags first.
            walkBoxes(b, body + 4, box_end, depth + 1, found, quarter_turn);
        } else if (std.mem.eql(u8, kind, "iprp") or std.mem.eql(u8, kind, "ipco")) {
            walkBoxes(b, body, box_end, depth + 1, found, quarter_turn);
        } else if (std.mem.eql(u8, kind, "ispe")) {
            if (be32(b, body + 4)) |w| if (be32(b, body + 8)) |h| {
                const bigger = if (found.*) |f| @as(u64, w) * h > @as(u64, f.width) * f.height else true;
                if (bigger) found.* = nonzero(w, h) orelse found.*;
            };
        } else if (std.mem.eql(u8, kind, "irot")) {
            if (body < box_end) quarter_turn.* = (b[body] & 1) == 1;
        }
        i = box_end;
    }
}

/// The largest image in an icon file.
fn ico(b: []const u8) ?Size {
    const count = le16(b, 4) orelse return null;
    var best: ?Size = null;
    var k: usize = 0;
    while (k < count) : (k += 1) {
        const e = 6 + k * 16;
        if (e + 2 > b.len) break;
        const w: u32 = if (b[e] == 0) 256 else b[e];
        const h: u32 = if (b[e + 1] == 0) 256 else b[e + 1];
        if (best == null or w * h > best.?.width * best.?.height) best = .{ .width = w, .height = h };
    }
    return best;
}

/// An SVG whose root element sets `width` and `height` in pixels. Other
/// SVGs (only a viewBox, or sizes in % or em) are sized by the page, so
/// they get no dimensions.
fn svg(b: []const u8) ?Size {
    const head = b[0..@min(b.len, 4096)];
    const start = std.mem.indexOf(u8, head, "<svg") orelse return null;
    const tag_end = std.mem.indexOfScalarPos(u8, head, start, '>') orelse return null;
    const tag = head[start + 4 .. tag_end];
    const w = svgLength(attr(tag, "width") orelse return null) orelse return null;
    const h = svgLength(attr(tag, "height") orelse return null) orelse return null;
    return nonzero(w, h);
}

fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, tag, i, name)) |at| {
        i = at + name.len;
        // A whole attribute name: preceded by whitespace, then "=".
        if (at == 0 or !std.ascii.isWhitespace(tag[at - 1])) continue;
        var j = at + name.len;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and std.ascii.isWhitespace(tag[j])) j += 1;
        if (j >= tag.len or (tag[j] != '"' and tag[j] != '\'')) return null;
        const end = std.mem.indexOfScalarPos(u8, tag, j + 1, tag[j]) orelse return null;
        return tag[j + 1 .. end];
    }
    return null;
}

fn svgLength(s: []const u8) ?u32 {
    var v = std.mem.trim(u8, s, " \t\r\n");
    if (std.mem.endsWith(u8, v, "px")) v = v[0 .. v.len - 2];
    const f = std.fmt.parseFloat(f64, v) catch return null;
    if (!(f >= 1 and f < 1e6)) return null;
    return @intFromFloat(@round(f));
}

const testing = std.testing;

test "png and gif" {
    const p = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x06\x40\x00\x00\x03\x84\x08\x06\x00\x00\x00";
    try testing.expectEqual(Size{ .width = 1600, .height = 900 }, of(p).?);
    try testing.expectEqual(Size{ .width = 3, .height = 2 }, of("GIF89a\x03\x00\x02\x00\x00").?);
    try testing.expect(of("\x89PNG\r\n\x1a\n") == null);
}

test "jpeg with an exif orientation" {
    // SOI, APP1 (Exif, big-endian, IFD0 with Orientation = 6), SOF0 (h=2, w=3).
    const exif = "Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00";
    const app1 = "\xff\xe1\x00\x1e" ++ exif;
    const sof = "\xff\xc0\x00\x11\x08\x00\x02\x00\x03\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01";
    try testing.expectEqual(Size{ .width = 3, .height = 2 }, of("\xff\xd8" ++ sof).?);
    try testing.expectEqual(Size{ .width = 2, .height = 3 }, of("\xff\xd8" ++ app1 ++ sof).?);
    try testing.expect(of("\xff\xd8\xff\xda\x00\x02") == null);
}

test "webp" {
    const vp8x = "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x2b\x01\x00\xc7\x00\x00";
    try testing.expectEqual(Size{ .width = 300, .height = 200 }, of(vp8x).?);
    // 400x301 lossless: bits = 399 | 300 << 14.
    var vp8l = "RIFF\x00\x00\x00\x00WEBPVP8L\x00\x00\x00\x00\x2f\x00\x00\x00\x00\x00\x00\x00\x00\x00".*;
    std.mem.writeInt(u32, vp8l[21..25], 399 | 300 << 14, .little);
    try testing.expectEqual(Size{ .width = 400, .height = 301 }, of(&vp8l).?);
}

test "avif" {
    const ispe = "\x00\x00\x00\x14ispe\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x80";
    const irot = "\x00\x00\x00\x09irot\x01";
    const ipco = "\x00\x00\x00\x25ipco" ++ ispe ++ irot;
    const iprp = "\x00\x00\x00\x2diprp" ++ ipco;
    const meta = "\x00\x00\x00\x39meta\x00\x00\x00\x00" ++ iprp;
    const ftyp = "\x00\x00\x00\x10ftypavif\x00\x00\x00\x00";
    try testing.expectEqual(Size{ .width = 128, .height = 256 }, of(ftyp ++ meta).?);
}

test "ico and svg" {
    try testing.expectEqual(Size{ .width = 256, .height = 32 }, of("\x00\x00\x01\x00\x02\x00" ++ "\x10\x10" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x20" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00").?);
    try testing.expectEqual(Size{ .width = 24, .height = 12 }, of("<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24px\" height='12'>").?);
    try testing.expect(of("<svg viewBox=\"0 0 24 24\">") == null);
    try testing.expect(of("<svg width=\"100%\" height=\"100%\">") == null);
    try testing.expect(of("<svg stroke-width=\"2\" width=\"5\">") == null);
}
