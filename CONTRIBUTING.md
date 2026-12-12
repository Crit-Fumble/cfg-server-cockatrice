# Contributing to cfg-server-cockatrice

This repo is a thin container around Servatrice and its browser client: a `Dockerfile`, an `entrypoint.sh`, a MariaDB
and an nginx config, two small patches to Webatrice and one boot test. **Docker is the only prerequisite.**

## Build and run locally

```bash
docker build -t cfg-server-cockatrice:local .
docker run --rm -p 4748:4748 -p 8080:8080 -v "$PWD/data:/data" --user "$(id -u):$(id -g)" \
  -e COCKATRICE_SEATS='alice admin alice-password-1' cfg-server-cockatrice:local
```

Run `test/boot.sh` after any change (CI runs it before every publish). It refuses malformed seat lists, signs each
seat in over the WebSocket the way each client does (`test/login.mjs`, in a node container: a plain password,
Webatrice's hash, and the desktop client's challenge and scrypt upgrade), checks the page (`test/page.mjs`), reboots
with a changed seat list, and checks that `docker stop` shuts MariaDB down cleanly.

Moving to a new Servatrice release means changing three things together in the `Dockerfile`: the `FROM` tag and
digest, `SERVATRICE_TAG`/`SERVATRICE_VERSION`, and `SERVATRICE_COMMIT` (the commit the tag names). The schema
migrations are fetched from that commit, and the entrypoint applies them to an existing volume at boot.

Moving Webatrice means changing `WEBATRICE_VERSION`, `WEBATRICE_COMMIT` and `WEBATRICE_PROTOCOL_COMMIT` together: the
last is the Cockatrice commit Webatrice's `vendor/cockatrice` submodule names at the new commit. Both patches in
`webatrice/` must still apply (the build stops if one does not), and the build's own checks must pass: no Google font
request, no other server listed, no analytics id.

## Commit messages and PRs

Use [Conventional Commits](https://www.conventionalcommits.org/) (`feat`, `fix`, `chore`, `docs`, `ci`, `build`).
Fork, branch from `next` (the release-candidate branch; `main` is released truth and only ever fast-forwarded to),
describe how you tested the container, and explain the *why* in the PR description.

## License

Contributions are accepted under [AGPL-3.0-only](LICENSE). Never vendor upstream's sources.
