//! hyde: a static site generator compatible with Jekyll.
//!
//! The core reads a site (pages, collections including posts, layouts,
//! static files), renders it with Liquid (zliquid) and markdown (zmark), and
//! writes it out. Everything else is a plugin: see `Plugin`.
const std = @import("std");

pub const liquid = @import("zliquid");
pub const zmark = @import("zmark");
pub const site = @import("site.zig");
pub const Site = site.Site;
pub const Document = site.Document;
pub const Collection = site.Collection;
pub const StaticFile = site.StaticFile;
pub const Layout = site.Layout;
pub const Options = site.Options;
pub const plugin = @import("plugin.zig");
pub const Plugin = plugin.Plugin;
pub const CodeHighlighter = plugin.CodeHighlighter;
pub const markdown = @import("markdown.zig");
pub const filters = @import("filters.zig");
pub const util = @import("util.zig");
pub const yaml = @import("yaml.zig");
pub const links = @import("links.zig");
pub const incremental = @import("incremental.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("yaml.zig");
    _ = @import("util.zig");
    _ = @import("site.zig");
    _ = @import("markdown.zig");
    _ = @import("links.zig");
    _ = @import("filters.zig");
    _ = @import("incremental.zig");
}
