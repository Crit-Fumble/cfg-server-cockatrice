# cfg-server-cockatrice

A container around [Servatrice](https://github.com/Cockatrice/Cockatrice), the server for
[Cockatrice](https://cockatrice.github.io/), the open-source tabletop for multiplayer card games.
Crit-Fumble's Server Manager uses it to host one server per member under the `kind=cockatrice` adapter.

The base is upstream's own image (`ghcr.io/cockatrice/servatrice`), pinned by digest. This image adds a MariaDB
inside the same container and an entrypoint that writes one account per seat on every boot, so nobody signs in
without a seat: registration is off and unregistered names are refused. The server carries no card data; the client
fetches its own.

## Run standalone

```sh
mkdir -p data
docker run --rm -p 4748:4748 -v "$PWD/data:/data" --user "$(id -u):$(id -g)" \
  -e COCKATRICE_SEATS=$'alice admin alice-password-1\nbob player bob-password-1' \
  ghcr.io/crit-fumble/cfg-server-cockatrice:latest
```

In the Cockatrice client, connect to your host on port **4748** and sign in as `alice` or `bob`. The client speaks
WebSocket on that port (and on 443, 80 and 8080); this image serves WebSocket only, which is the transport upstream
keeps. Behind a TLS reverse proxy on 443, proxy the WebSocket to 4748 and set `COCKATRICE_TRUSTED_PROXIES`.

## Config (env vars)

| var | default | meaning |
|---|---|---|
| `COCKATRICE_SEATS` | _(required)_ | one seat per line: `<name> <role> <password>`. Name: 3-20 of `A-Z a-z 0-9 _ . -`, starting with a letter or digit, unique ignoring case. Role: `admin`, `moderator` or `player`. Password: 8-128 of `A-Z a-z 0-9 _ . ~ + / = -`. |
| `COCKATRICE_SERVER_NAME` | `Cockatrice server` | the name the client shows |
| `COCKATRICE_TRUSTED_PROXIES` | _(empty)_ | comma-separated hostnames or addresses of reverse proxies whose `X-Forwarded-For` names the real client, resolved once at boot |
| `COCKATRICE_MAX_USERS` | `50` | users online at once |

**Seats are rewritten on every boot.** A listed seat gets its account with that password and role; an account
whose seat is gone is deactivated, never deleted, so its decks and replays return if the seat does. A password
changed from inside the client lasts until the next boot.

`/data/mysql` holds the database: accounts, server-side decks, replays. It must belong to the uid the container runs
as (`1000` unless you pass `--user`). Servatrice's settings are generated at each boot into `/tmp`; they are not
meant to be edited.

## CFG-hosted usage

> ℹ️ **`cfg-core-server` is a private CFG repo.** The paths below are named for orientation, not links you can open.
> Nothing in this repo depends on them: the container runs standalone with the `docker run` above.

Core-server provisions one container per `UserAppInstallation` through the Server Manager kind registry, passes the
server's seats in `COCKATRICE_SEATS`, and its edge proxies `wss://<slug>.cockatrice.cfghost.com/` to the container's
port 4748. Members connect the desktop client to that host on port 443.

## Build and test

```sh
docker build -t cfg-server-cockatrice:local .
test/boot.sh   # Docker is the only prerequisite
```

CI publishes `ghcr.io/crit-fumble/cfg-server-cockatrice` on tagged releases (see `.github/workflows/build.yml`).

## License

This repo's own files are AGPL-3.0-only. The image it builds contains Servatrice, which is GPL-2.0 (© the Cockatrice
developers; source at <https://github.com/Cockatrice/Cockatrice>, at the commit the Dockerfile's `SERVATRICE_COMMIT`
names), and MariaDB, which is GPL-2.0. Neither is vendored here.
