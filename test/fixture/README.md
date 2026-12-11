# Fixture site

`zig build test` builds `site/` (with the build time fixed at 2025-01-01) and
fails unless the output is exactly the files in `expected/`. It also fails on
broken internal links.

The site covers config, posts (dates, categories, tags, excerpts,
`published: false`, future posts, previous/next), a collection with output and
one without, custom and pretty permalinks, `baseurl`, layouts, Markdown pages,
static files, excluded files, Liquid with Jekyll's filters, and the `seo`,
`feed`, `sitemap` and `redirect_from` plugins.

`expected/` is hyde's output, checked against Jekyll 4.4 (with
jekyll-seo-tag 2.8.0) building the same site. The two differ only in
whitespace and in the generator's name:

```sh
echo 'time: 2025-01-01 00:00:00 +0000' > /tmp/time.yml
jekyll build -s test/fixture/site -d /tmp/jekyll-site --config test/fixture/site/_config.yml,/tmp/time.yml
IGNORE_WHITESPACE=1 tools/compare.sh test/fixture/site /tmp/jekyll-site /tmp/time.yml
```

After a change that is meant to change the output, run
`zig build update-fixture` and review the diff to `expected/`. When adding to
the site, check the new output against Jekyll as above.
