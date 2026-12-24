# Caddy with the caddy-ratelimit plugin (caddy/sites/_rate-limits.caddy uses it). Stock Caddy has
# no rate limiter, and plugins are compiled in, so this builds Caddy from source with xcaddy and
# copies the result into the same official image as before.
#
# docker-compose.yml builds it, on the server (pull_policy: build): the first deploy after a
# change here compiles it (a minute or two, about 500 MB of memory while it runs); after that the
# build is cached and takes a second. Nothing is pushed to a registry.
#
# To update: change CADDY_VERSION (both FROM lines and the build line) and the plugin's version
# together, and check the plugin's changes first. The plugin's version is a commit on its main
# branch (go list -m github.com/mholt/caddy-ratelimit@master): its last release, v0.1.0 (2024),
# lacks ipv6_prefix and disable_metrics, which the config uses. Go checks every module's
# checksum against sum.golang.org while it builds.
FROM caddy:2.11.9-builder-alpine AS builder
RUN xcaddy build v2.11.9 \
    --with github.com/mholt/caddy-ratelimit@v0.1.1-0.20260612195517-5625512f24f6

FROM caddy:2.11.9-alpine
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
