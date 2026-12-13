# cfg-server-cockatrice

A container around [Servatrice](https://github.com/Cockatrice/Cockatrice), the server for
[Cockatrice](https://cockatrice.github.io/), the open-source tabletop for multiplayer card games.
Crit-Fumble's Server Manager uses it to host one server per member under the `kind=cockatrice` adapter.

The base is upstream's own image (`ghcr.io/cockatrice/servatrice`), pinned by digest. This image adds a MariaDB
inside the same container and an entrypoint that writes one account per seat on every boot, so nobody signs in
without a seat: registration is off and unregistered names are refused. It also serves
[Webatrice](https://github.com/Cockatrice/Webatrice), Cockatrice's browser client, so players can join from a browser
with no install. The server carries no card data; each client fetches its own.

## Run standalone

```sh
mkdir -p data
docker run --rm -p 4748:4748 -p 8080:8080 -v "$PWD/data:/data" --user "$(id -u):$(id -g)" \
  -e COCKATRICE_SEATS=$'alice admin alice-password-1\nbob player bob-password-1' \
  ghcr.io/crit-fumble/cfg-server-cockatrice:latest
```

- **Desktop client:** connect to your host on port **4748** and sign in as `alice` or `bob`. The client speaks
  WebSocket on that port (and on 443, 80 and 8080); this image serves WebSocket only, which is the transport upstream
  keeps.
- **Browser:** open <http://localhost:8080/>. The page lists one server, the one serving it, and its socket is
  `/servatrice` on the same address. The browser hashes the password with Web Crypto, which it allows only on
  `https://` or `localhost`, so serve the page through TLS anywhere else.

Behind a TLS reverse proxy on 443, proxy `/servatrice` (a WebSocket) to 4748 or 8080 and everything else to 8080, and
set `COCKATRICE_TRUSTED_PROXIES`.

## Config (env vars)

| var | default | meaning |
|---|---|---|
| `COCKATRICE_SEATS` | _(required)_ | one seat per line: `<name> <role> <password>`. Name: 3-20 of `A-Z a-z 0-9 _ . -`, starting with a letter or digit, unique ignoring case. Role: `admin`, `moderator` or `player`. Password: 8-128 of `A-Z a-z 0-9 _ . ~ + / = -`. |
| `COCKATRICE_SERVER_NAME` | `Cockatrice server` | the name the client shows |
| `COCKATRICE_TRUSTED_PROXIES` | _(empty)_ | comma-separated hostnames or addresses of reverse proxies whose `X-Forwarded-For` names the real client, resolved once at boot |
| `COCKATRICE_MAX_USERS` | `50` | users online at once |
| `COCKATRICE_FRAME_ANCESTORS` | `'self'` | who may show the page in a frame: space-separated CSP `frame-ancestors` sources, each `'self'` or an `https://` origin whose host may start with `*.`. Anything else stops the container at boot. |

**Seats are rewritten on every boot.** A listed seat gets its account with that password and role; an account
whose seat is gone is deactivated, never deleted, so its decks and replays return if the seat does. A password
changed from inside the client lasts until the next boot.

**Both clients sign in with the same password.** The entrypoint stores each password in Servatrice's salted legacy
format, the one Webatrice signs in with. The desktop client upgrades its own account to scrypt when it signs in; the
entrypoint sets a fresh `legacy_backup_key` at every boot, so Servatrice keeps a sealed copy of the old hash and the
browser still gets in. The next boot writes the legacy format again.

`/data/mysql` holds the database: accounts, server-side decks, replays. It must belong to the uid the container runs
as (`1000` unless you pass `--user`). Servatrice's settings are generated at each boot into `/tmp`; they are not
meant to be edited.

## The browser client

Webatrice is built in the image from the commit the Dockerfile's `WEBATRICE_COMMIT` names, with the patches in
`webatrice/`:

- `own-server.patch` lists only the server serving the page, and keeps plain `ws://` for a local address with a port.
- `local-fonts.patch` takes the page's fonts from the `@fontsource` packages, served by the image, so the page asks
  Google for nothing.
- `no-account-links.patch` takes "Create an account" and "Forgot Password" off the login page: registration is off,
  and each seat's name and password come from whoever runs the server.

Card pictures and card data come from [Scryfall](https://scryfall.com/), the only outside site the page's
Content-Security-Policy allows (`rootfs/etc/nginx/nginx.conf`). Webatrice's analytics start only with a measurement id
in `env.js`, and this build has none; the image build fails if that changes.

## CFG-hosted usage

> ℹ️ **`cfg-core-server` is a private CFG repo.** The paths below are named for orientation, not links you can open.
> Nothing in this repo depends on them: the container runs standalone with the `docker run` above.

Core-server provisions one container per `UserAppInstallation` through the Server Manager kind registry, passes the
server's seats in `COCKATRICE_SEATS`, and its edge proxies `wss://<slug>.cockatrice.cfghost.com/servatrice` to the
container's port 4748. Members connect the desktop client to that host on port 443. Every other path on the host goes
to port 8080, the browser client, for the server's host and its seats once they have signed in to Crit-Fumble.

## Build and test

```sh
docker build -t cfg-server-cockatrice:local .
test/boot.sh   # Docker is the only prerequisite
```

CI publishes `ghcr.io/crit-fumble/cfg-server-cockatrice` on tagged releases (see `.github/workflows/build.yml`).

## License

This repo's own files are AGPL-3.0-only. The image it builds contains:

- Servatrice, GPL-2.0 (© the Cockatrice developers; source at <https://github.com/Cockatrice/Cockatrice>, at the commit
  the Dockerfile's `SERVATRICE_COMMIT` names);
- Webatrice, GPL-2.0 (© the Cockatrice developers; source at <https://github.com/Cockatrice/Webatrice>, at the commit
  `WEBATRICE_COMMIT` names, changed by the patches in `webatrice/`);
- the Open Sans, Teko and Nunito fonts, SIL Open Font License 1.1, from [Fontsource](https://fontsource.org/);
- MariaDB and nginx, from Debian's packages.

None is vendored here. The page serves the Webatrice and font license texts under `/licenses/`.
