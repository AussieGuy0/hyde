# Hyde

A Jekyll-compatible static site generator in Zig. It builds a Jekyll site as
it is (config, front matter, layouts, posts, collections and Liquid) in tens
of milliseconds.

Requires Zig 0.17.1.

## Usage

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/hyde build -s site                # writes site/_site
./zig-out/bin/hyde serve -s site --livereload   # http://127.0.0.1:4000/
./zig-out/bin/hyde check -s site                # fails on broken links
```

`hyde --help` lists the options. `--time` (or `SOURCE_DATE_EPOCH`) fixes
`site.time` for reproducible builds, and `JEKYLL_ENV` sets
`jekyll.environment`.

`hyde serve` rebuilds when the source changes, `_config.yml` included, and
keeps serving the last good build if a rebuild fails. Rebuilds are
incremental: only the pages a change can affect are rendered again, and only
files whose content changed are written. As `jekyll serve` does, it sets
`site.url` to the server's address in development and serves the site under
its `baseurl`. `--livereload` reloads open pages after each rebuild.

Every build warns about internal links (`href` and `src`, `#anchors`
included) that lead nowhere; `hyde check` fails on them instead, for CI.
External links aren't checked. `check_links: false` in the config turns the
warnings off.

## Features

- Config and front matter in strict YAML 1.2: `yes` and `no` are strings, and
  YAML it doesn't support (anchors, tags, duplicate keys, ...) is an error
  naming the file and line.
- Liquid with [zliquid](https://github.com/AussieGuy0/zliquid) and Jekyll's
  filters, parsed strictly: unknown tags and malformed tags are errors, shown
  with the file, line and column and the offending line.
- Markdown as CommonMark with [zmark](https://github.com/AussieGuy0/zmark),
  with smart punctuation and GitHub-style heading ids.
- Layouts, pages, static files and collections (`_posts` included), with
  Jekyll's permalinks.

## Plugins

Everything else is a plugin in `plugins/`, enabled by name in the config's
`plugins:` list. Jekyll's gem names work:

- `seo` (jekyll-seo-tag), `feed` (jekyll-feed), `sitemap` (jekyll-sitemap)
  and `redirect_from` (jekyll-redirect-from).
- `highlight`: Rouge-compatible highlighting for Java, Kotlin, JavaScript,
  Ruby, shell, YAML, XML, HTML, CSS, INI and Clojure.

A plugin is a `hyde.Plugin` (`src/plugin.zig`) with optional hooks: `setup`,
`generate`, `post_render` and `post_write`. For example:

```zig
const std = @import("std");
const hyde = @import("hyde");

pub const plugin = hyde.Plugin{
    .names = &.{"hello"},
    .setup = setup,
};

fn setup(site: *hyde.Site) !void {
    try site.registerTag("hello", .{ .render = hello });
}

fn hello(data: ?*anyopaque, a: std.mem.Allocator, ctx: *hyde.liquid.Context, markup: []const u8, body: ?[]const u8) anyerror![]const u8 {
    _ = .{ data, a, ctx, markup, body };
    return "Hello!";
}
```

## Development

```sh
zig build test             # unit tests, and the fixture site in test/fixture
zig build update-fixture   # after an intended output change
# Diff with a Jekyll build of the same site, ignoring whitespace
IGNORE_WHITESPACE=1 tools/compare.sh site path/to/jekyll/_site
```
