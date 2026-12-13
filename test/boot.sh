#!/usr/bin/env bash
#
# Boots the image as an arbitrary uid and proves, over the WebSocket the clients use:
#   - a malformed seat list ends the container at once with exit 1;
#   - each seat signs in with its own password, a wrong password is refused, and a
#     name that is not a seat is refused (no guest logins);
#   - Webatrice's sign-in (the legacy hash) works, before and after the desktop
#     client's sign-in upgrades the account to scrypt;
#   - every seat, whatever its role, enters the room where games are made;
#   - port 8080 serves Webatrice's page with its own fonts and no other server listed,
#     and the WebSocket at /servatrice on that same origin;
#   - only the page's own origin may frame it, unless COCKATRICE_FRAME_ANCESTORS names
#     others, and a value that is not a list of sources ends the container;
#   - a reboot with a changed seat list changes a password and deactivates a
#     dropped seat;
#   - `docker stop` shuts MariaDB down cleanly and the container exits 0.
#
# Docker is the only prerequisite: the sign-ins run in a node container that
# shares the server's network namespace. Builds the image unless IMAGE names one.
#
#   test/boot.sh
#   IMAGE=ghcr.io/crit-fumble/cfg-server-cockatrice:next test/boot.sh
#
# GITHUB_TOKEN, when set, is passed to the sign-in script for its one GitHub API
# call (the list of upstream .proto files), which is rate-limited without it.

set -euo pipefail

cd "$(dirname "$0")/.."
IMAGE="${IMAGE:-cfg-server-cockatrice:test}"
NODE_IMAGE="node:22-alpine@sha256:0e1754758c2df4cfa3e68d59e2e1b7374bb7fd9ea6328eaaacf15cc934af8202"
RUN="ck-boot-$$"
WORK="$(mktemp -d)"

cleanup() {
  docker rm -f "$RUN" >/dev/null 2>&1 || true
  docker run --rm -v "$WORK:/w" --entrypoint rm "$NODE_IMAGE" -rf /w/data >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

if [ -z "${IMAGE_PREBUILT:-}" ] && [ "$IMAGE" = "cfg-server-cockatrice:test" ]; then
  docker build -t "$IMAGE" .
fi

echo "== a malformed seat list is refused"
for seats in '' 'ab admin password1' 'alice owner password1' 'alice admin short' $'alice admin pass1234\nALICE player pass5678'; do
  rc=0
  docker run --rm -e "COCKATRICE_SEATS=$seats" "$IMAGE" >"$WORK/bad.log" 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || { cat "$WORK/bad.log"; fail "expected exit 1 for seats '$seats', got $rc"; }
  grep -q 'FATAL' "$WORK/bad.log" || { cat "$WORK/bad.log"; fail "no FATAL line for seats '$seats'"; }
done

echo "== a frame-ancestors value that is not a list of sources is refused"
for ancestors in "https://a.example; script-src *" 'http://a.example' "'none'" 'https://a.example"'; do
  rc=0
  docker run --rm -e 'COCKATRICE_SEATS=alice admin pass1234' -e "COCKATRICE_FRAME_ANCESTORS=$ancestors" "$IMAGE" \
    >"$WORK/bad.log" 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || { cat "$WORK/bad.log"; fail "expected exit 1 for frame-ancestors '$ancestors', got $rc"; }
  grep -q 'FATAL: COCKATRICE_FRAME_ANCESTORS' "$WORK/bad.log" || { cat "$WORK/bad.log"; fail "no FATAL line for '$ancestors'"; }
done

mkdir -p "$WORK/data"
chmod 0777 "$WORK/data"

# `boot <seats> [frame-ancestors]`
boot() {
  docker rm -f "$RUN" >/dev/null 2>&1 || true
  docker run -d --name "$RUN" --user 9000:9000 -v "$WORK/data:/data" \
    -e COCKATRICE_SERVER_NAME="boot test" -e "COCKATRICE_SEATS=$1" \
    ${2:+-e "COCKATRICE_FRAME_ANCESTORS=$2"} "$IMAGE" >/dev/null
  local i
  for i in $(seq 1 60); do
    case "$(docker inspect "$RUN" --format '{{.State.Health.Status}}')" in
      healthy) return 0 ;;
      unhealthy) break ;;
    esac
    docker inspect "$RUN" --format '{{.State.Running}}' | grep -q true || break
    sleep 2
  done
  docker logs "$RUN" 2>&1 | tail -40
  fail "the server did not become healthy"
}

# Each argument is `<name> <password> <expected response code> [plain|web|desktop] [port]`,
# in order: a desktop sign-in changes how the account is stored for the ones after it.
logins() {
  docker run --rm --network "container:$RUN" -v "$PWD:/repo:ro" -e GITHUB_TOKEN="${GITHUB_TOKEN:-}" \
    "$NODE_IMAGE" sh -ec '
      mkdir /w && cd /w
      npm install --silent --no-audit --no-fund protobufjs@7.4.0 >/dev/null
      cp -r /repo/test /repo/Dockerfile /w/
      for c in "$@"; do
        set -- $c
        node test/login.mjs "ws://127.0.0.1:${5:-4748}/servatrice" "$1" "$2" "$3" "${4:-plain}"
      done
    ' sh "$@" || fail "a sign-in did not get the expected answer"
}

# The page on 8080, read from inside the server's network namespace. `page [frame-ancestors]`
page() {
  docker run --rm --network "container:$RUN" -v "$PWD:/repo:ro" "$NODE_IMAGE" node /repo/test/page.mjs http://127.0.0.1:8080 "$@" ||
    fail "the page on port 8080 is not Webatrice as this image builds it"
}

echo "== first boot: three seats"
boot $'host admin host-password-1\nplayer_one player player-password-1\nmod.two moderator mod-password-1'
logins \
  "host host-password-1 RespOk" \
  "player_one player-password-1 RespOk" \
  "mod.two mod-password-1 RespOk" \
  "player_one not-the-password RespWrongPassword" \
  "stranger some-password-1 RespRegistrationRequired"

echo "== Webatrice signs in, before and after the desktop client upgrades the account"
logins \
  "player_one player-password-1 RespOk web" \
  "player_one not-the-password RespWrongPassword web" \
  "stranger some-password-1 RespRegistrationRequired web" \
  "player_one player-password-1 RespOk desktop" \
  "player_one player-password-1 RespOk web" \
  "player_one not-the-password RespWrongPassword web" \
  "player_one player-password-1 RespOk desktop" \
  "host host-password-1 RespOk web 8080" \
  "mod.two mod-password-1 RespOk desktop"

echo "== the page"
page

echo "== stop is clean"
docker stop "$RUN" >/dev/null
[ "$(docker inspect "$RUN" --format '{{.State.ExitCode}}')" = 0 ] || { docker logs "$RUN" 2>&1 | tail -20; fail "nonzero exit on stop"; }
docker logs "$RUN" 2>&1 | grep -q 'mariadbd: Shutdown complete' || fail "MariaDB did not shut down cleanly"

echo "== reboot: a new password, a dropped seat, an upgraded account back in the browser's format, a site that may frame it"
boot $'host admin host-password-2\nmod.two moderator mod-password-1' "'self' https://*.example.com"
page "'self' https://*.example.com"
logins \
  "host host-password-2 RespOk" \
  "host host-password-1 RespWrongPassword" \
  "player_one player-password-1 RespAccountNotActivated" \
  "mod.two mod-password-1 RespOk" \
  "mod.two mod-password-1 RespOk web"

docker stop "$RUN" >/dev/null
echo "PASS"
