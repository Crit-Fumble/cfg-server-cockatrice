# syntax=docker/dockerfile:1.7
#
# cfg-server-cockatrice — Servatrice, the server for the Cockatrice card-game
# tabletop, with its accounts in a MariaDB inside the same container.
#
# Upstream's own image is the base, pinned by digest: it already carries the
# servatrice binary, Qt's MySQL driver and the schema. This image adds MariaDB,
# tini and openssl, and an entrypoint that seeds one account per seat from the
# environment on every boot (see entrypoint.sh). One container, because the
# platform runs one container per server: a per-server database sidecar is the
# pattern it rejects.
#
# Clients connect over WebSocket only, on 4748. The Cockatrice desktop client
# speaks WebSocket when the port it is given is 443, 80, 4748 or 8080
# (libcockatrice_network remote_client.cpp, connectToHost), and upstream marks
# the raw TCP listener for removal, so this image turns it off.
#
# Build:
#   docker build -t cfg-server-cockatrice:local .
#
# Run (local test; COCKATRICE_SEATS is required, there is no default):
#   docker run --rm -p 4748:4748 -v /tmp/cockatrice-data:/data \
#     -e COCKATRICE_SEATS='alice admin a-long-password' cfg-server-cockatrice:local
#   then connect the Cockatrice client to localhost, port 4748, as alice.

ARG SERVATRICE_VERSION=3.1.2
ARG SERVATRICE_TAG=2026-10-25-Release-3.1.2
# The commit SERVATRICE_TAG names. A tag can move; a commit cannot.
ARG SERVATRICE_COMMIT=bbc7e462ff0e9fd5391a0626e6f46fc79223aad5

FROM ghcr.io/cockatrice/servatrice:2026-10-25-Release-3.1.2@sha256:d5c218c6ca31dc9bb7a6054db74e3017b6f681530588b28c843bd7c3cbe492df

ARG SERVATRICE_VERSION
ARG SERVATRICE_TAG
ARG SERVATRICE_COMMIT
LABEL org.opencontainers.image.title="cfg-server-cockatrice"
LABEL org.opencontainers.image.description="Crit-Fumble Servatrice (Cockatrice) server container"
LABEL org.opencontainers.image.source="https://github.com/Crit-Fumble/cfg-server-cockatrice"
LABEL org.opencontainers.image.licenses="AGPL-3.0-only"
# The release workflow's metadata action overwrites org.opencontainers.image.version
# with our git tag; the cfg.* labels survive publishing.
LABEL cfg.upstream.version="${SERVATRICE_VERSION}"
LABEL cfg.upstream.tag="${SERVATRICE_TAG}"
LABEL cfg.upstream.commit="${SERVATRICE_COMMIT}"
ENV SERVATRICE_VERSION="${SERVATRICE_VERSION}"

# The schema migrations are not in upstream's image, only the full schema. A
# volume made by an older release needs them to reach the schema this binary
# expects, or servatrice refuses the database.
ADD --keep-git-dir=false \
  "https://github.com/Cockatrice/Cockatrice.git#${SERVATRICE_COMMIT}:servatrice/migrations" \
  /usr/local/share/servatrice/migrations

# bash for `wait -n` (the supervisor exits when either process dies); tini as
# PID 1 to forward SIGTERM, so MariaDB shuts down cleanly instead of replaying
# its redo log; openssl for the scrypt verifiers the entrypoint writes.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
         mariadb-server tini openssl ca-certificates \
    && rm -rf /var/lib/apt/lists/* /var/lib/mysql /etc/mysql/mariadb.conf.d/50-server.cnf \
    && mkdir -p /data && chown 1000:1000 /data

COPY rootfs/ /
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

# Nothing here runs as root, and the uid may be one the image has never heard of
# (the platform runs each member's server as that member's own uid). Everything
# a process writes goes in one of two places:
#   /data             the per-server mount (the database); it must belong to that uid.
#   /tmp/cockatrice   the database socket and the generated servatrice.ini, made
#                     at start, mode 0700, by that uid.
USER 1000:1000
ENV HOME=/tmp \
    LANG=C.UTF-8 \
    MYSQL_UNIX_PORT=/tmp/cockatrice/mysqld/mysqld.sock
WORKDIR /tmp
EXPOSE 4748/tcp

# Ready once the WebSocket listener accepts a connection, which the entrypoint
# allows only after the database is up and the seats are written.
HEALTHCHECK --interval=10s --timeout=5s --start-period=60s --retries=3 \
  CMD bash -c 'exec 3<>/dev/tcp/127.0.0.1/4748' || exit 1

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint.sh"]
