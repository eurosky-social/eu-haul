# Local atproto network for migration testing

`docker-compose.atproto-dev.yml` adds a throwaway atproto network to the
development stack, so migrations can run end to end without touching real
PDSes or plc.directory. It uses `@atproto/dev-env` from npm (pinned in
`dev/atproto-dev/package.json`) and runs in memory: every start is a fresh
network with freshly seeded fixtures.

| Service | URL | Notes |
|---|---|---|
| PLC directory | http://localhost:2582 | `ATP_PLC_HOST` for the app |
| Source PDS | http://localhost:2583 | handles `*.test`, fixture accounts live here |
| Target PDS | http://localhost:2584 | handles `*.test2`, no invite code |
| Fixtures and mail | http://localhost:2589 | `/fixtures`, `/emails`, `/emails/latest?to=<email>` |
| eu-haul | http://localhost:3001 | as usual |

## Start

```bash
docker compose -f docker-compose.yml -f docker-compose.atproto-dev.yml up -d
```

The first start runs `npm ci` in the `atproto-dev` container (cached in a
volume afterwards). When it is healthy, the fixture list is at
http://localhost:2589/fixtures and in `docker compose logs atproto-dev`.

## Fixture accounts

Defined in `FIXTURES` in `dev/atproto-dev/start.mjs`. Every password is
`<name>-pass` and every email is `<name>@test.com`. DIDs change on every start.

| Handle | Contents | Exercises |
|---|---|---|
| `alice.test` | profile with avatar, 25 posts (4 with images), follows, preferences, 2 spaces (8 records) | everything, spaces included |
| `bob.test` | 3 posts, a follow | the plain path |
| `carol.test` | 500 posts, 40 blobs | volume, batching, progress |
| `dan.test` | an empty account | nothing to move |

Migrate to the target PDS (`http://localhost:2584`) with a new handle under
`.test2`, e.g. `alice.test2`.

## Run a migration

**Through the wizard:** open http://localhost:3001, enter `alice.test` /
`alice-pass`, target PDS `http://localhost:2584` (type the `http://`), new
handle `alice.test2`. The handle field's typeahead searches the real Bluesky
network and may swap in a suggestion when the field loses focus: check it still
says `alice.test` before continuing. The app's own emails are not sent in
development (`MAILER_DELIVERY_METHOD=test`); the email verification code is in
the mail subject in the mailer's log:

```bash
docker compose logs eurosky-sidekiq-critical | grep 'verification code'
```

The PLC token email comes from the source PDS and is captured by the dev
network:

```bash
curl -s 'http://localhost:2589/emails/latest?to=alice@test.com'
```

**Scripted:** `dev/atproto-dev/migrate.rb` does what the wizard would store,
verifies the email, feeds the PLC token and waits for the end:

```bash
docker compose exec eurosky-web bin/rails runner dev/atproto-dev/migrate.rb alice
```

Each fixture migrates once per network start; restart `atproto-dev` for a
fresh set.

**A move that fails before the PLC step, then starts again** (EUR-735):
`dev/atproto-dev/retry_after_failure.rb` cancels a first move at the PLC
step, shows what the wizard's `check_did_on_pds` answers, and runs the same
move again through `POST /migrations` to the end, on the account the first
one left on the target. `STOP_AFTER_FIRST=1` stops after the first move, to
try the wizard by hand; `SKIP_FIRST=1` starts from a failed move that already
left an account.

```bash
docker compose exec eurosky-web bin/rails runner dev/atproto-dev/retry_after_failure.rb bob
```

The containers' `DATABASE_URL` points at the development database: run RSpec
with a test one, or the suite cleans the development data.

## How it fits together

dev-env PDSes put `http://localhost:<port>` in DID documents, so the app has
to reach them on its own `localhost`. The override therefore runs
`eurosky-web` and both Sidekiq services in the `atproto-dev` container's
network namespace (`network_mode: service:atproto-dev`), which is also why
port 3001 is published by `atproto-dev`. The browser reaches the same ports on
the host, so the wizard's client-side login works too.

The override also sets, for web and Sidekiq:

- `ATP_PLC_HOST=http://localhost:2582`
- `HANDLE_RESOLUTION_PDS_HOSTS=http://localhost:2583,http://localhost:2584`:
  `*.test` handles have no DNS or well-known, so the app asks these PDSes
  (before bsky.social) to resolve them.
- `MOVE_SPACES=true`

Recreating `atproto-dev` wipes the network and detaches web/Sidekiq from it;
`up -d` with both files recreates them. Migrations already in the app's
database refer to DIDs that no longer exist after a restart.

## Known gaps

- There is no AppView: the wizard's handle typeahead and anything that reads
  `app.bsky.*` views return nothing.
