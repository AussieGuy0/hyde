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
its `baseurl`. `--livereload` refreshes open pages after each rebuild, swapping in the new body and keeping the scroll position.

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
- `asset_url`, a filter for cache busting: `{{ '/css/site.css' | asset_url }}`
  is the file's `relative_url` with a hash of its content appended
  (`/css/site.css?v=1a2b3c4d`), so browsers fetch it again exactly when it
  changes. Naming a file that doesn't exist is an error. Under `hyde serve`,
  changing the file re-renders only the pages that use it.

## Plugins

Everything else is a plugin in `plugins/`, enabled by name in the config's
`plugins:` list. Jekyll's gem names work:

- `seo` (jekyll-seo-tag), `feed` (jekyll-feed), `sitemap` (jekyll-sitemap)
  and `redirect_from` (jekyll-redirect-from).
- `highlight`: Rouge-compatible highlighting for Java, Kotlin, JavaScript,
  Ruby, shell, YAML, XML, HTML, CSS, INI and Clojure.
- `social_cards`: a 1200x630 PNG for each post with its title, the site's
  name, a footer and the date, for link previews. It becomes the post's
  `image`, which `seo` writes as `og:image`. Posts with their own `image`, or
  `social_card: false`, are left alone. It is configured under
  `social_cards:`, with every setting optional:

  ```yaml
  social_cards:
    collections: [posts]           # which collections get cards
    dir: /assets/social-cards      # where the images are written
    background: "#ffffff"
    color: "#111111"               # the title
    muted: "#6b7280"               # the footer and date
    accent: "#2563eb"              # the top bar and site name
    site_name: My Site             # default: site.title
    footer: example.com            # default: site.url without the scheme
    title_font: fonts/Bold.ttf     # TrueType fonts with glyf outlines;
    text_font: fonts/Regular.ttf   # default: Noto Sans (Latin only)
  ```

  Fonts are drawn without kerning. The bundled fonts cover Latin text, and a
  build warns about title characters the title font lacks. `hyde serve` sets
  `site.url` to the local address, so set `footer` if the default footer
  shouldn't say `localhost` while serving.
- `images`: gives every `<img>` of a local image its `width` and `height`,
  read from the file (PNG, JPEG, GIF, WebP, AVIF, ICO, and SVGs with
  absolute sizes), so the page doesn't jump while the image loads. All but
  the first image of a page get `loading="lazy" decoding="async"`, except
  icons of 64px or less. Attributes already on a tag are kept, so add
  `loading="eager"` to keep an image from being lazy. Because the sizes are
  in pixels, a stylesheet that shrinks images with `max-width: 100%` also
  needs `height: auto`. It also warns about image files over `max_size`,
  about images without alt text (skipped for `role="presentation"` or
  `aria-hidden="true"`), and about images loaded over `http://`. Every
  setting is optional:

  ```yaml
  images:
    dimensions: true   # add width and height
    lazy: true         # add loading="lazy"
    max_size: 300kb    # warn about larger files (false: never)
    alt: true          # warn about images without alt text
  ```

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
zig build test
# Diff with a Jekyll build of the same site, ignoring whitespace
IGNORE_WHITESPACE=1 tools/compare.sh site path/to/jekyll/_site
```
