#!/usr/bin/env bash
#
# cfg-server-cockatrice entrypoint.
#
# Runs MariaDB, Servatrice and nginx (Webatrice's page, port 8080) in one
# container and supervises all three. On every boot it rewrites Servatrice's
# accounts from COCKATRICE_SEATS, so the seat list it was started with is the
# whole list of people who can sign in:
#   - a listed seat gets its account, with that password and that role;
#   - an account not listed is deactivated, never deleted, so its decks and
#     replays come back with it if the seat does.
# A password changed from inside the client lasts until the next boot.
#
# Passwords are stored in Servatrice's legacy salted SHA-512, the one format
# Webatrice signs in with. The desktop client signs in to such an account by
# challenge-response and then upgrades it to scrypt; the legacy backup key, made
# fresh each boot, keeps the old hash sealed beside the new one, so the browser
# still signs in after the desktop app has.
#
# Everything runs as the uid the container was started with; there is no root
# step. /data must belong to that uid. tini is PID 1; SIGTERM stops nginx and
# Servatrice, then shuts MariaDB down cleanly. When any process exits on its own,
# the others are stopped and the container exits non-zero, so the restart policy acts.
#
# Env:
#   COCKATRICE_SEATS            REQUIRED. One seat per line: `<name> <role> <password>`.
#                               name      3-20 of [A-Za-z0-9_.-], starting with a letter or digit;
#                                         unique, ignoring case (Servatrice compares names that way)
#                               role      admin | moderator | player
#                               password  8-128 of [A-Za-z0-9_.~+/=-]
#   COCKATRICE_SERVER_NAME      shown in the client. Default "Cockatrice server".
#   COCKATRICE_TRUSTED_PROXIES  comma-separated hostnames or addresses of reverse proxies whose
#                               X-Forwarded-For names the real client, resolved once at boot.
#                               Empty: only loopback is trusted, and a client is its socket's peer.
#   COCKATRICE_MAX_USERS        users online at once. Default 50.
#   COCKATRICE_FRAME_ANCESTORS  who may show the page in a frame: the CSP frame-ancestors sources,
#                               space-separated, each 'self' or an https origin whose host may
#                               start with *. (a site that frames the page). Default 'self'.

set -euo pipefail

DATA_DIR=/data
MYSQL_DIR="$DATA_DIR/mysql"
RUN_DIR=/tmp/cockatrice
SOCKET="$RUN_DIR/mysqld/mysqld.sock"
INI="$RUN_DIR/servatrice.ini"
SHARE=/usr/local/share/servatrice
DB_NAME=servatrice
DB_USER=servatrice
WS_PORT=4748
WEB_PORT=8080

SERVER_NAME="${COCKATRICE_SERVER_NAME:-Cockatrice server}"
TRUSTED_PROXIES="${COCKATRICE_TRUSTED_PROXIES:-}"
MAX_USERS="${COCKATRICE_MAX_USERS:-50}"
SELF_ONLY="'self'"
FRAME_ANCESTORS="${COCKATRICE_FRAME_ANCESTORS:-$SELF_ONLY}"

log() { echo "[cfg-server-cockatrice] $*"; }
die() { echo "[cfg-server-cockatrice] FATAL: $*" >&2; exit 1; }

sql() { mariadb --socket="$SOCKET" -uroot "$@"; }

# ── Seats ────────────────────────────────────────────────────────────────────
# Parsed and checked before anything starts: a malformed list ends the container
# at once rather than boot a server that admits the wrong people.
SEAT_NAMES=()
SEAT_ROLES=()
SEAT_PASSWORDS=()

parse_seats() {
  [ -n "${COCKATRICE_SEATS:-}" ] || die "COCKATRICE_SEATS is required — refusing to boot a server nobody can sign in to"
  local line name role password extra lower
  local -A seen=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [ -n "${line//[[:space:]]/}" ] || continue
    read -r name role password extra <<<"$line"
    [ -z "${extra:-}" ] || die "a seat line has more than three fields (name role password)"
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{2,19}$ ]] || die "seat name '$name' is not 3-20 of [A-Za-z0-9_.-] starting with a letter or digit"
    [[ "$role" =~ ^(admin|moderator|player)$ ]] || die "seat '$name' has role '$role'; expected admin, moderator or player"
    [[ "${password:-}" =~ ^[A-Za-z0-9_.~+/=-]{8,128}$ ]] || die "seat '$name' has no password of 8-128 allowed characters"
    lower="${name,,}"
    [ -z "${seen[$lower]:-}" ] || die "seat name '$name' is listed twice (names ignore case)"
    seen[$lower]=1
    SEAT_NAMES+=("$name")
    SEAT_ROLES+=("$role")
    SEAT_PASSWORDS+=("$password")
  done <<<"$COCKATRICE_SEATS"
  [ "${#SEAT_NAMES[@]}" -gt 0 ] || die "COCKATRICE_SEATS lists no seats"
  [[ "$MAX_USERS" =~ ^[1-9][0-9]{0,3}$ ]] || die "COCKATRICE_MAX_USERS must be a number from 1 to 9999"
}

# Each source is checked whole, so nothing but sources can reach the policy nginx sends: no quote,
# semicolon, dollar sign or space inside one, hence no second directive and no nginx syntax.
FRAME_SOURCE_RE="^('self'|https://(\\*\\.)?[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*(:[0-9]{1,5})?)$"

# `read -a` splits on whitespace without globbing, so a *. host stays as written.
FRAME_SOURCES=()

check_frame_ancestors() {
  local source
  read -r -a FRAME_SOURCES <<<"$FRAME_ANCESTORS"
  for source in "${FRAME_SOURCES[@]}"; do
    [[ "$source" =~ $FRAME_SOURCE_RE ]] ||
      die "COCKATRICE_FRAME_ANCESTORS source '$source' is not 'self' or an https origin (a host may start with *.)"
  done
  [ "${#FRAME_SOURCES[@]}" -ge 1 ] && [ "${#FRAME_SOURCES[@]}" -le 8 ] ||
    die "COCKATRICE_FRAME_ANCESTORS must name 1 to 8 sources"
}

# The page's frame-ancestors, read by nginx.conf's include.
write_frame_ancestors() {
  printf 'set $frame_ancestors "%s";\n' "${FRAME_SOURCES[*]}" >"$RUN_DIR/nginx/frame-ancestors.conf"
}

role_bits() {
  case "$1" in
    admin) echo 1 ;;
    moderator) echo 2 ;;
    *) echo 0 ;;
  esac
}

# 16 characters of [0-9A-Za-z], the salt alphabet Servatrice itself uses.
legacy_salt() {
  local salt=""
  while [ "${#salt}" -lt 16 ]; do
    salt+="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"
  done
  printf '%s' "${salt:0:16}"
}

# Servatrice's legacy password hash: the salt, then base64 of SHA-512 applied
# 1000 times to salt+password (libcockatrice_utility passwordhasher.cpp,
# computeHash). MariaDB does the rounds; TO_BASE64 wraps its output, so the
# newlines go. The password was checked by parse_seats, so it carries no quote.
legacy_hash() {
  local salt="$1" password="$2" hash
  hash="$(sql -N -e "WITH RECURSIVE r (i, v) AS (
      SELECT 1, UNHEX(SHA2('$salt$password', 512))
      UNION ALL SELECT i + 1, UNHEX(SHA2(v, 512)) FROM r WHERE i < 1000
    ) SELECT REPLACE(TO_BASE64(v), CHAR(10), '') FROM r WHERE i = 1000")"
  [ "${#hash}" -eq 88 ] || die "MariaDB did not derive a password hash"
  printf '%s%s' "$salt" "$hash"
}

# ── Filesystem ───────────────────────────────────────────────────────────────
prepare_filesystem() {
  [ "$(id -u)" != 0 ] || die "this image does not run as root — start it as uid 1000 (the default) or any other uid with --user"
  [ -w "$DATA_DIR" ] || die "/data is not writable by uid $(id -u) — the mount must belong to the user the container runs as"
  mkdir -p "$MYSQL_DIR"
  mkdir -p -m 0700 "$RUN_DIR"
  [ -O "$RUN_DIR" ] || die "$RUN_DIR belongs to another uid"
  mkdir -p -m 0700 "$RUN_DIR/mysqld" "$RUN_DIR/nginx"
}

# ── Database ─────────────────────────────────────────────────────────────────
start_mariadb() {
  if [ ! -d "$MYSQL_DIR/mysql" ]; then
    log "initialising the database (first boot)"
    # `normal`, not `socket`: socket auth admits an OS user by NAME, and a uid
    # given with --user has none. root has no password; the socket, in a 0700
    # dir, with no network listener, is what guards it.
    mariadb-install-db --datadir="$MYSQL_DIR" --auth-root-authentication-method=normal \
      --skip-test-db >/dev/null || die "mariadb-install-db failed"
    FIRST_BOOT=1
  fi

  log "starting MariaDB"
  mariadbd --datadir="$MYSQL_DIR" &
  MARIADB_PID=$!
  local waited=0
  until mariadb-admin --socket="$SOCKET" -uroot ping >/dev/null 2>&1; do
    kill -0 "$MARIADB_PID" 2>/dev/null || die "MariaDB exited during startup"
    sleep 1
    waited=$((waited + 1))
    [ "$waited" -lt 90 ] || die "MariaDB did not become ready within 90s"
  done
  log "MariaDB ready after ${waited}s"
  # mariadb-install-db also makes root@<build host name> accounts, which
  # skip-name-resolve can never match; they only add a warning to every boot.
  if [ -n "${FIRST_BOOT:-}" ]; then
    sql -e "DELETE FROM mysql.global_priv WHERE User = 'root' AND Host <> 'localhost';
            DELETE FROM mysql.proxies_priv WHERE Host <> 'localhost'; FLUSH PRIVILEGES;" ||
      die "removing the unused root accounts failed"
  fi
}

shipped_schema_version() {
  sed -n 's/^INSERT INTO cockatrice_schema_version VALUES(\([0-9]*\));.*/\1/p' "$SHARE/servatrice.sql" | head -n1
}

prepare_schema() {
  local target current file next
  target="$(shipped_schema_version)"
  [ -n "$target" ] || die "cannot read the schema version from $SHARE/servatrice.sql"
  sql -e "CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"

  current="$(sql -N "$DB_NAME" -e 'select version from cockatrice_schema_version limit 1' 2>/dev/null || true)"
  if [ -z "$current" ]; then
    log "creating the schema (version $target)"
    sql "$DB_NAME" <"$SHARE/servatrice.sql" || die "loading servatrice.sql failed"
    return
  fi

  while [ "$current" -lt "$target" ]; do
    next=$((current + 1))
    file="$(printf '%s/migrations/servatrice_%04d_to_%04d.sql' "$SHARE" "$current" "$next")"
    [ -f "$file" ] || die "the database is at schema $current and no migration to $next ships in this image"
    log "migrating the schema from $current to $next"
    sql "$DB_NAME" <"$file" || die "$(basename "$file") failed"
    current="$(sql -N "$DB_NAME" -e 'select version from cockatrice_schema_version limit 1')"
    [ "$current" = "$next" ] || die "$(basename "$file") left the schema at $current, not $next"
  done
  [ "$current" = "$target" ] || die "the database is at schema $current, newer than this image's $target"
}

# Servatrice's own login. Generated each boot and never leaves this container:
# it is in the 0600 ini under the 0700 run dir, and the database has no
# network listener.
prepare_db_user() {
  DB_PASS="$(openssl rand -hex 24)"
  sql <<-SQL || die "creating the servatrice database login failed"
	CREATE USER IF NOT EXISTS '$DB_USER'@'localhost';
	ALTER USER '$DB_USER'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('$DB_PASS');
	GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
	FLUSH PRIVILEGES;
	SQL
}

# Names, roles and passwords were checked by parse_seats, so none of them can
# carry a quote or a backslash into this SQL; hashes are base64.
write_seats() {
  local i name bits hash values=() names=()
  for i in "${!SEAT_NAMES[@]}"; do
    name="${SEAT_NAMES[$i]}"
    bits="$(role_bits "${SEAT_ROLES[$i]}")"
    hash="$(legacy_hash "$(legacy_salt)" "${SEAT_PASSWORDS[$i]}")"
    values+=("($bits, '$name', '', '$hash', '', '', '', UTC_TIMESTAMP(), 1, '', '', 'NONE', UTC_TIMESTAMP(), UTC_TIMESTAMP(), UTC_TIMESTAMP())")
    names+=("'$name'")
  done
  local IFS=,
  sql "$DB_NAME" <<-SQL || die "writing the seats failed"
	START TRANSACTION;
	INSERT INTO cockatrice_users
	  (admin, name, realname, password_sha512, email, country, avatar_bmp, registrationDate, active,
	   clientid, adminnotes, privlevel, privlevelStartDate, privlevelEndDate, passwordLastChangedDate)
	VALUES ${values[*]}
	ON DUPLICATE KEY UPDATE
	  admin = VALUES(admin), password_sha512 = VALUES(password_sha512), password_legacy_backup = '',
	  password_legacy_backup_used_at = NULL, active = 1, force_password_change = 0,
	  passwordLastChangedDate = UTC_TIMESTAMP();
	UPDATE cockatrice_users SET active = 0, admin = 0 WHERE name NOT IN (${names[*]});
	COMMIT;
	SQL
  log "seats written: ${#SEAT_NAMES[@]}"
}

# ── Servatrice ───────────────────────────────────────────────────────────────
# Exact addresses only: Servatrice compares trusted_sources entry by entry, and
# reads the file again only on an admin's reload from the client. So a proxy that
# comes back on a new address is trusted again from this server's next boot; until
# then its clients share the proxy's address, which max_users_per_address=0 keeps
# from capping how many can connect.
resolve_trusted() {
  local out=(127.0.0.1 ::1) entry addrs
  local IFS=,
  for entry in $TRUSTED_PROXIES; do
    entry="${entry//[[:space:]]/}"
    [ -n "$entry" ] || continue
    addrs="$(getent ahosts "$entry" | awk '{print $1}' | sort -u | paste -sd, -)"
    if [ -z "$addrs" ]; then
      log "WARNING: trusted proxy '$entry' does not resolve; its clients will all share its address" >&2
      continue
    fi
    out+=("$addrs")
  done
  printf '%s' "${out[*]}"
}

write_ini() {
  local trusted="$1"
  umask 077
  cat >"$INI" <<-INI
	[server]
	name="$SERVER_NAME"
	id=1
	number_pools=0
	websocket_number_pools=1
	websocket_host=any
	websocket_port=$WS_PORT
	web_socket_ip_header=X-Forwarded-For
	writelog=0
	clientkeepalive=1
	max_player_inactivity_time=15
	requireclientid=false
	idleclienttimeout=3600

	[authentication]
	method=sql
	regonly=true

	[users]
	minnamelength=3
	maxnamelength=20
	allowedpunctuation=_.-
	allowpunctuationprefix=false
	disallowedwords=""
	minpasswordlength=8

	[registration]
	enabled=false

	[forgotpassword]
	enable=false

	[database]
	type=mysql
	prefix=cockatrice
	hostname=localhost
	database=$DB_NAME
	user=$DB_USER
	password=$DB_PASS

	[rooms]
	method=config
	roomlist\\size=1
	roomlist\\1\\name="Tables"
	roomlist\\1\\description="Start or join a game."
	roomlist\\1\\permissionlevel=none
	roomlist\\1\\privilegelevel=none
	roomlist\\1\\autojoin=true
	roomlist\\1\\joinmessage=""
	roomlist\\1\\chathistorysize=100
	roomlist\\1\\game_types\\size=1
	roomlist\\1\\game_types\\1\\name="Casual"

	[security]
	authentication_strictness=mixed
	legacy_backup_key=$LEGACY_BACKUP_KEY
	enable_max_user_limit=true
	max_users_total=$MAX_USERS
	max_users_websocket=$MAX_USERS
	max_users_per_address=0
	trusted_sources="$trusted"
	INI
  umask 022
}

# ── Supervision ──────────────────────────────────────────────────────────────
NGINX_PID=""
SERVATRICE_PID=""
MARIADB_PID=""

shutdown() {
  log "stopping"
  if [ -n "$NGINX_PID" ] && kill -0 "$NGINX_PID" 2>/dev/null; then
    kill -QUIT "$NGINX_PID" 2>/dev/null || true
    wait "$NGINX_PID" 2>/dev/null || true
  fi
  if [ -n "$SERVATRICE_PID" ] && kill -0 "$SERVATRICE_PID" 2>/dev/null; then
    kill -TERM "$SERVATRICE_PID" 2>/dev/null || true
    wait "$SERVATRICE_PID" 2>/dev/null || true
  fi
  if [ -n "$MARIADB_PID" ] && kill -0 "$MARIADB_PID" 2>/dev/null; then
    mariadb-admin --socket="$SOCKET" -uroot shutdown 2>/dev/null || kill -TERM "$MARIADB_PID" 2>/dev/null || true
    wait "$MARIADB_PID" 2>/dev/null || true
  fi
}

on_term() {
  trap - TERM INT
  shutdown
  exit 0
}

main() {
  parse_seats
  check_frame_ancestors
  prepare_filesystem
  write_frame_ancestors
  trap on_term TERM INT
  start_mariadb
  prepare_schema
  prepare_db_user
  write_seats

  local trusted
  trusted="$(resolve_trusted)"
  # Seals each upgraded account's legacy hash. A boot rewrites every account in
  # the legacy format and clears its backup, so no backup outlives its key.
  LEGACY_BACKUP_KEY="$(openssl rand -hex 32)"
  write_ini "$trusted"
  log "trusted proxies: $trusted"

  log "starting Servatrice $SERVATRICE_VERSION on WebSocket port $WS_PORT"
  servatrice --config "$INI" --log-to-console &
  SERVATRICE_PID=$!

  log "starting nginx: Webatrice and /servatrice on port $WEB_PORT"
  # -e: nginx opens its compiled-in error log before it reads the config, and that
  # default file is not this uid's to write.
  nginx -e /dev/stderr -g 'daemon off;' &
  NGINX_PID=$!

  local rc=0
  wait -n "$SERVATRICE_PID" "$MARIADB_PID" "$NGINX_PID" || rc=$?
  log "a managed process exited (status $rc)"
  trap - TERM INT
  shutdown
  exit $((rc == 0 ? 1 : rc))
}

main "$@"
