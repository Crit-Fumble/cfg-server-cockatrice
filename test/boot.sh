#!/usr/bin/env bash
#
# Boots the image as an arbitrary uid and proves, over the WebSocket the client uses:
#   - a malformed seat list ends the container at once with exit 1;
#   - each seat signs in with its own password, a wrong password is refused, and a
#     name that is not a seat is refused (no guest logins);
#   - every seat, whatever its role, enters the room where games are made;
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

mkdir -p "$WORK/data"
chmod 0777 "$WORK/data"

boot() {
  docker rm -f "$RUN" >/dev/null 2>&1 || true
  docker run -d --name "$RUN" --user 9000:9000 -v "$WORK/data:/data" \
    -e COCKATRICE_SERVER_NAME="boot test" -e "COCKATRICE_SEATS=$1" "$IMAGE" >/dev/null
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

# Each argument is `<name> <password> <expected response code>`.
logins() {
  docker run --rm --network "container:$RUN" -v "$PWD:/repo:ro" -e GITHUB_TOKEN="${GITHUB_TOKEN:-}" \
    "$NODE_IMAGE" sh -ec '
      mkdir /w && cd /w
      npm install --silent --no-audit --no-fund protobufjs@7.4.0 >/dev/null
      cp -r /repo/test /repo/Dockerfile /w/
      for c in "$@"; do
        set -- $c
        node test/login.mjs ws://127.0.0.1:4748/servatrice "$1" "$2" "$3"
      done
    ' sh "$@" || fail "a sign-in did not get the expected answer"
}

echo "== first boot: three seats"
boot $'host admin host-password-1\nplayer_one player player-password-1\nmod.two moderator mod-password-1'
logins \
  "host host-password-1 RespOk" \
  "player_one player-password-1 RespOk" \
  "mod.two mod-password-1 RespOk" \
  "player_one not-the-password RespWrongPassword" \
  "stranger some-password-1 RespRegistrationRequired"

echo "== stop is clean"
docker stop "$RUN" >/dev/null
[ "$(docker inspect "$RUN" --format '{{.State.ExitCode}}')" = 0 ] || { docker logs "$RUN" 2>&1 | tail -20; fail "nonzero exit on stop"; }
docker logs "$RUN" 2>&1 | grep -q 'mariadbd: Shutdown complete' || fail "MariaDB did not shut down cleanly"

echo "== reboot: a new password, a dropped seat"
boot $'host admin host-password-2\nmod.two moderator mod-password-1'
logins \
  "host host-password-2 RespOk" \
  "host host-password-1 RespWrongPassword" \
  "player_one player-password-1 RespAccountNotActivated" \
  "mod.two mod-password-1 RespOk"

docker stop "$RUN" >/dev/null
echo "PASS"
