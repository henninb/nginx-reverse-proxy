# Caddy with the layer4 plugin, which the TCP streams need. The config and
# certificates are mounted, not baked in. Built by ./proxy-toggle.sh.
FROM caddy:2.11.9-builder-alpine AS builder
RUN xcaddy build v2.11.9 --with github.com/mholt/caddy-l4@v0.1.3

FROM caddy:2.11.9-alpine
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
