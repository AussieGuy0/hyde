//! The plugins built into hyde. Add a plugin by putting its file in this
//! folder and listing it here. Plugins run in this order.
const hyde = @import("hyde");

pub const highlight = @import("highlight.zig");

pub const all = [_]hyde.Plugin{
    @import("highlight.zig").plugin,
    @import("seo.zig").plugin,
    @import("redirect_from.zig").plugin,
    @import("feed.zig").plugin,
    @import("social_cards.zig").plugin,
    @import("images.zig").plugin,
    // Last, so it sees the pages the others add.
    @import("sitemap.zig").plugin,
};

test {
    _ = @import("highlight.zig");
    _ = @import("seo.zig");
    _ = @import("feed.zig");
    _ = @import("redirect_from.zig");
    _ = @import("sitemap.zig");
    _ = @import("social_cards.zig");
    _ = @import("images.zig");
}
