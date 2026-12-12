# syntax=docker/dockerfile:1.7
#
# cfg-server-cockatrice — Servatrice, the server for the Cockatrice card-game
# tabletop, with its accounts in a MariaDB inside the same container, and
# Webatrice, its browser client, served beside it.
#
# Upstream's own image is the base, pinned by digest: it already carries the
# servatrice binary, Qt's MySQL driver and the schema. This image adds MariaDB,
# tini, openssl and nginx, an entrypoint that seeds one account per seat from the
# environment on every boot (see entrypoint.sh), and Webatrice built from a pinned
# commit in the stage below. One container, because the platform runs one
# container per server: a per-server database sidecar is the pattern it rejects.
#
# Two ports:
#   4748  Servatrice's WebSocket. The Cockatrice desktop client speaks WebSocket
#         when the port it is given is 443, 80, 4748 or 8080 (libcockatrice_network
#         remote_client.cpp, connectToHost), and upstream marks the raw TCP listener
#         for removal, so this image turns it off.
#   8080  nginx: Webatrice's page, and the same WebSocket at /servatrice, so the
#         page and its socket share one origin.
#
# Build:
#   docker build -t cfg-server-cockatrice:local .
#
# Run (local test; COCKATRICE_SEATS is required, there is no default):
#   docker run --rm -p 8080:8080 -v /tmp/cockatrice-data:/data \
#     -e COCKATRICE_SEATS='alice admin a-long-password' cfg-server-cockatrice:local
#   then open http://localhost:8080/ and sign in as alice.

ARG SERVATRICE_VERSION=3.1.2
ARG SERVATRICE_TAG=2026-10-25-Release-3.1.2
# The commit SERVATRICE_TAG names. A tag can move; a commit cannot.
ARG SERVATRICE_COMMIT=bbc7e462ff0e9fd5391a0626e6f46fc79223aad5

# Webatrice 5.3.0. WEBATRICE_PROTOCOL_COMMIT is the Cockatrice commit that Webatrice's
# vendor/cockatrice submodule names at WEBATRICE_COMMIT: the .proto files its client
# code is generated from. The two move together.
ARG WEBATRICE_VERSION=5.3.0
ARG WEBATRICE_COMMIT=e4777017436e42b616067db1195b9caad8bb6dc4
ARG WEBATRICE_PROTOCOL_COMMIT=63143f941643dc2f46f658cb51ea3b5727da3e56

# ── Webatrice, built where the build runs: the output is static files ─────────
FROM --platform=$BUILDPLATFORM node:22-bookworm@sha256:a9d1a8d55c021ed343f07bf360b214da01a663c00e1ea1ab925e64b296611a31 AS webatrice

ARG WEBATRICE_COMMIT
ARG WEBATRICE_PROTOCOL_COMMIT
ENV TURBO_TELEMETRY_DISABLED=1 \
    npm_config_update_notifier=false

# The git dir stays: Webatrice's prebuild writes the commit it was built from into version.txt.
ADD --keep-git-dir=true "https://github.com/Cockatrice/Webatrice.git#${WEBATRICE_COMMIT}" /src
ADD --keep-git-dir=false \
  "https://github.com/Cockatrice/Cockatrice.git#${WEBATRICE_PROTOCOL_COMMIT}:libcockatrice_protocol" \
  /src/vendor/cockatrice/libcockatrice_protocol

# The page's fonts, served with it rather than fetched from Google (webatrice/local-fonts.patch).
# All three are SIL Open Font License 1.1; their license files ship with the page.
ADD --checksum=sha256:5114f0012711fba0c93e0e138d0c556cef63a549216a88f05a849b07855a7878 \
  https://registry.npmjs.org/@fontsource/open-sans/-/open-sans-5.3.1.tgz /fonts/open-sans.tgz
ADD --checksum=sha256:4982e68c75a2805974e87e17c0ad194e038820e505827103645cb7e62b69c9b3 \
  https://registry.npmjs.org/@fontsource/teko/-/teko-5.3.1.tgz /fonts/teko.tgz
ADD --checksum=sha256:dd5e0f0375ebfaf534354807743d83b196d4a4622f48ef7986fcc3d707621505 \
  https://registry.npmjs.org/@fontsource/nunito/-/nunito-5.3.1.tgz /fonts/nunito.tgz

WORKDIR /src
# --ignore-scripts: the root `prepare` would fetch the submodule (added above) and arm git hooks.
RUN npm ci --ignore-scripts --no-audit --no-fund
RUN for font in open-sans teko nunito; do \
      mkdir -p "node_modules/@fontsource/$font" && \
      tar -xzf "/fonts/$font.tgz" -C "node_modules/@fontsource/$font" --strip-components=1; \
    done

COPY webatrice/*.patch /patches/
RUN git apply --verbose /patches/*.patch

RUN node_modules/.bin/turbo run build --filter @cockatrice/webatrice

# What the page must never do, checked on what was built: ask Google for fonts, list another
# server, or carry an analytics measurement id (src/services/analytics.ts starts nothing without one).
RUN set -eu; out=packages/webatrice/build; \
    if grep -rlE 'fonts\.googleapis\.com|fonts\.gstatic\.com' "$out"; then echo "the build asks Google for fonts" >&2; exit 1; fi; \
    if grep -rlE 'chickatrice|cockatrice\.us|tetrarch\.co' "$out"; then echo "the build lists another server" >&2; exit 1; fi; \
    grep -q 'RR_GA_KEY: ""' "$out/env.js"; \
    ls "$out"/assets/*.woff2 >/dev/null; \
    mkdir -p "$out/licenses"; \
    cp LICENSE "$out/licenses/webatrice-GPL-2.0.txt"; \
    for font in open-sans teko nunito; do cp "node_modules/@fontsource/$font/LICENSE" "$out/licenses/$font-OFL-1.1.txt"; done

# ── The server ───────────────────────────────────────────────────────────────
FROM ghcr.io/cockatrice/servatrice:2026-10-25-Release-3.1.2@sha256:d5c218c6ca31dc9bb7a6054db74e3017b6f681530588b28c843bd7c3cbe492df

ARG SERVATRICE_VERSION
ARG SERVATRICE_TAG
ARG SERVATRICE_COMMIT
ARG WEBATRICE_VERSION
ARG WEBATRICE_COMMIT
LABEL org.opencontainers.image.title="cfg-server-cockatrice"
LABEL org.opencontainers.image.description="Crit-Fumble Servatrice (Cockatrice) server container, with the Webatrice browser client"
LABEL org.opencontainers.image.source="https://github.com/Crit-Fumble/cfg-server-cockatrice"
LABEL org.opencontainers.image.licenses="AGPL-3.0-only"
# The release workflow's metadata action overwrites org.opencontainers.image.version
# with our git tag; the cfg.* labels survive publishing.
LABEL cfg.upstream.version="${SERVATRICE_VERSION}"
LABEL cfg.upstream.tag="${SERVATRICE_TAG}"
LABEL cfg.upstream.commit="${SERVATRICE_COMMIT}"
LABEL cfg.webatrice.version="${WEBATRICE_VERSION}"
LABEL cfg.webatrice.commit="${WEBATRICE_COMMIT}"
ENV SERVATRICE_VERSION="${SERVATRICE_VERSION}"

# The schema migrations are not in upstream's image, only the full schema. A
# volume made by an older release needs them to reach the schema this binary
# expects, or servatrice refuses the database.
ADD --keep-git-dir=false \
  "https://github.com/Cockatrice/Cockatrice.git#${SERVATRICE_COMMIT}:servatrice/migrations" \
  /usr/local/share/servatrice/migrations

# bash for `wait -n` (the supervisor exits when any process dies); tini as PID 1
# to forward SIGTERM, so MariaDB shuts down cleanly instead of replaying its redo
# log; openssl for the per-boot secrets and salts; nginx for the page.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
         mariadb-server tini openssl ca-certificates nginx \
    && rm -rf /var/lib/apt/lists/* /var/lib/mysql /etc/mysql/mariadb.conf.d/50-server.cnf \
         /etc/nginx/sites-enabled /etc/nginx/sites-available /etc/nginx/conf.d /var/www/html \
    && mkdir -p /data && chown 1000:1000 /data

COPY --from=webatrice /src/packages/webatrice/build/ /usr/share/webatrice/
COPY rootfs/ /
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

# Nothing here runs as root, and the uid may be one the image has never heard of
# (the platform runs each member's server as that member's own uid). Everything
# a process writes goes in one of two places:
#   /data             the per-server mount (the database); it must belong to that uid.
#   /tmp/cockatrice   the database socket, nginx's pid and temp files and the
#                     generated servatrice.ini, made at start, mode 0700, by that uid.
USER 1000:1000
ENV HOME=/tmp \
    LANG=C.UTF-8 \
    MYSQL_UNIX_PORT=/tmp/cockatrice/mysqld/mysqld.sock
WORKDIR /tmp
EXPOSE 4748/tcp 8080/tcp

# Ready once the WebSocket listener and the page accept a connection, which the
# entrypoint allows only after the database is up and the seats are written.
HEALTHCHECK --interval=10s --timeout=5s --start-period=60s --retries=3 \
  CMD bash -c 'exec 3<>/dev/tcp/127.0.0.1/4748 && exec 4<>/dev/tcp/127.0.0.1/8080' || exit 1

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
