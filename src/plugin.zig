//! The plugin interface. A plugin is a set of optional hooks the core calls
//! at fixed points of a build. Plugins live in the top-level `plugins/`
//! folder and are listed in `plugins/plugins.zig`.
//!
//! A plugin runs when it is enabled: by default when one of its `names` is
//! listed under `plugins:` in `_config.yml` (Jekyll gem names are accepted as
//! aliases), or as its `enabled` hook decides.
const std = @import("std");
const Site = @import("site.zig").Site;
const Document = @import("site.zig").Document;

pub const Plugin = struct {
    /// The names that enable the plugin in `_config.yml`'s `plugins:` list.
    /// The first is its canonical name.
    names: []const []const u8,

    /// Decide whether the plugin runs, instead of the `plugins:` list.
    enabled: ?*const fn (site: *Site) bool = null,

    /// After the configuration is loaded, before anything is read: register
    /// Liquid tags and filters, a code highlighter, and so on.
    setup: ?*const fn (site: *Site) anyerror!void = null,

    /// After all files are read and before rendering: add or change
    /// documents and pages (Jekyll's generators).
    generate: ?*const fn (site: *Site) anyerror!void = null,

    /// After a document or page is rendered, with its final output in
    /// `doc.output`, which the hook may replace.
    post_render: ?*const fn (site: *Site, doc: *Document) anyerror!void = null,

    /// After every file has been written.
    post_write: ?*const fn (site: *Site) anyerror!void = null,

    pub fn name(self: Plugin) []const u8 {
        return self.names[0];
    }
};

/// Renders a fenced code block or `{% highlight %}` body to HTML. `lang` is
/// null when the block has no language.
pub const CodeHighlighter = struct {
    data: ?*anyopaque = null,
    /// The whole HTML for a markdown code block (e.g. Jekyll's
    /// `<div class="language-x highlighter-rouge">...`), or null to leave
    /// it as a plain `<pre><code>`.
    block: *const fn (data: ?*anyopaque, allocator: std.mem.Allocator, lang: ?[]const u8, code: []const u8) anyerror!?[]const u8,
    /// The whole HTML for an inline code span (e.g. `<code class="...">`).
    /// Without it, spans are plain `<code>`.
    span: ?*const fn (data: ?*anyopaque, allocator: std.mem.Allocator, code: []const u8) anyerror![]const u8 = null,
};
