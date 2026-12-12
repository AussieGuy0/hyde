//! A PNG encoder for 8-bit indexed-colour images.
const std = @import("std");
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;
const Crc32 = std.hash.Crc32;

/// Encode `pixels` (`width * height` palette indexes, row by row) with
/// `palette` (at most 256 colours) as a PNG.
pub fn encode(a: Allocator, width: u32, height: u32, palette: []const [3]u8, pixels: []const u8) ![]u8 {
    std.debug.assert(pixels.len == @as(usize, width) * height);
    std.debug.assert(palette.len > 0 and palette.len <= 256);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    // 8 bits per pixel, indexed colour, deflate, adaptive filtering, no
    // interlace.
    ihdr[8..13].* = .{ 8, 3, 0, 0, 0 };
    try chunk(w, "IHDR", &ihdr);
    try chunk(w, "PLTE", std.mem.sliceAsBytes(palette));

    // Each row starts with its filter type: 0, none, as suits a palette.
    const raw = try a.alloc(u8, (@as(usize, width) + 1) * height);
    defer a.free(raw);
    for (0..height) |y| {
        const dst = raw[y * (width + 1) ..][0 .. width + 1];
        dst[0] = 0;
        @memcpy(dst[1..], pixels[y * width ..][0..width]);
    }
    const data = try compress(a, raw);
    defer a.free(data);
    try chunk(w, "IDAT", data);
    try chunk(w, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}

fn compress(a: Allocator, raw: []const u8) ![]u8 {
    // The compressor needs room in its output buffer from the start.
    var out: std.Io.Writer.Allocating = try .initCapacity(a, raw.len / 8 + 64);
    defer out.deinit();
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var z = try flate.Compress.init(&out.writer, window, .zlib, .level_4);
    try z.writer.writeAll(raw);
    try z.finish();
    return out.toOwnedSlice();
}

test "encodes a PNG that decompresses to the rows" {
    const a = std.testing.allocator;
    const palette = [_][3]u8{ .{ 255, 255, 255 }, .{ 0, 0, 0 } };
    const pixels = [_]u8{ 0, 1, 1, 0 };
    const png = try encode(a, 2, 2, &palette, &pixels);
    defer a.free(png);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", png[0..8]);
    try std.testing.expectEqualStrings("IHDR", png[12..16]);
    try std.testing.expectEqualStrings("PLTE", png[37..41]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0, 0, 0 }, png[41..47]);
    try std.testing.expectEqualStrings("IEND", png[png.len - 8 .. png.len - 4]);
    // The IDAT payload inflates to a filter byte and the indexes per row.
    const idat = 47 + 4;
    const idat_len = std.mem.readInt(u32, png[idat..][0..4], .big);
    try std.testing.expectEqualStrings("IDAT", png[idat + 4 .. idat + 8]);
    var in: std.Io.Reader = .fixed(png[idat + 8 ..][0..idat_len]);
    var buf: [flate.max_window_len]u8 = undefined;
    var d: flate.Decompress = .init(&in, .zlib, &buf);
    var raw: [6]u8 = undefined;
    try d.reader.readSliceAll(&raw);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0, 1, 0 }, &raw);
}
