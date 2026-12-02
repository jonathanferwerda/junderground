# junderground remote access — staging-first deploy runbook

Draft for owner review, written 2026-12-01 from read-only inspection of
`/home/jawn/junderground`, `/home/jawn/jawnos`, and `ssh thejunderground`.
This is a plan. It does **not** deploy anything, restart the switch, or write to
`/home/jawn/junderground`, `/opt/junderground`, or the switch.

**Secret handling.** The TURN and SFU secrets live in root-owned
`/etc/junderground/turn.env` and `/etc/junderground/sfu.env`; the switch's SSH
key is `/home/jg/.ssh/id_ed25519`. Never paste those values into a command line,
a log, this file, or a commit. Use systemd `EnvironmentFile=` (PID 1 reads it as
root) and refer to the file path, not its contents. Do not run
`systemctl show -p Environment` or `cat /etc/junderground/*.env` for this work:
both print secrets.

---

## 1. Current vs target

| | Production (`thejunderground.com`) | Integration trunk | Stable trunk |
| --- | --- | --- | --- |
| checkout | `/opt/junderground` | local `/home/jawn/junderground` / `origin/working` | `origin/master` |
| branch | `master` | `working` (`remote-access` is the same sha locally) | `master` |
| commit | `013943318ac6659fbe47264b087167ebc8032c56` | `339068779c4c08b383add73d105332bb0c4523bc` | `1d251da26278daa8f5847e6216716718d8cda4bc` |
| README label | v0.1.16 | v0.1.17 | v0.1.17 |
| `Junderground.version` / `/v1/meta` `version` | `0.1.16` (verified live) | `0.1.17` | `0.1.17` |
| `mix.exs` version / release dir | `0.1.0` / `releases/0.1.0` | `0.1.17` / `releases/0.1.17` after build | `0.1.17` |
| `lib/junderground/remote.ex` | absent | present | absent |
| remote routes | absent (`/v1/meta` features has no `remote`) | present | absent |
| service | `junderground.service` active, `PORT=4100` | staging `junderground-staging.service`, `PORT=4200` | — |

> Since this table was written, the routes were promoted and deployed
> (`26dc52f`), the customer door was published, and the trusted-proxy fix landed;
> see §4.6 and §5. The customer-initiated help routes landed in `0502c51`; see
> §4.7.

Two version traps:

- `1d251da` and `3390687` both report `0.1.17`, and both have
  `mix.exs` version `0.1.17`. `/v1/meta` `version` does **not** distinguish
  "has the remote routes" from "does not". Verify by route probe and git sha.
- Production's release directory is `0.1.0` because `mix.exs` at `0139433` says
  `0.1.0`, while `lib/junderground.ex` says `0.1.16`. The README label is not a
  build identifier either.

### What `3390687` adds

- `lib/junderground/remote.ex:1-378` — a `GenServer` over a DETS table
  `:junderground_remote`; the file is `Path.join(data_dir, "remote.dets")`
  (`remote.ex:44-54`).
- `lib/junderground/application.ex:13` — starts `Junderground.Remote` in the
  serving supervisor.
- `lib/junderground/router.ex:960-1032` — **five** routes, not three:
  - signed House rail: `POST /v1/houses/:handle/remote/codes` (`:966`),
    `GET /v1/houses/:handle/remote/requests` (`:1008`),
    `POST /v1/houses/:handle/remote/requests/:code/confirm` (`:1018`);
  - public rail: `POST /v1/remote/redeem` (`:982`),
    `GET /v1/remote/session` (`:997`).
- `config/runtime.exs:27-29` — adds `JG_REMOTE_DOWNLOAD_URL` (default
  `https://thejunderground.com/downloads/JawnOS-Remote-Agent-Setup.exe`).
  **TURN env was already in `1d251da`** (`config/runtime.exs:19-20`); this commit
  does not add TURN settings.
- `docs/help/remote-access.md:1-20`, `test/remote_http_test.exs:1-196`, and
  regenerated tooling tests/`AGENT-INDEX.md`.

### Assumptions in the brief that inspection contradicts

- **There is no release symlink and no versioned release tree.** The unit runs
  the in-place path directly:
  `ExecStart=/opt/junderground/_build/prod/rel/junderground/bin/junderground start`
  (`/etc/systemd/system/junderground.service:20`). Rollback is by git ref plus a
  saved release tarball, not by flipping a symlink.
- **The commit adds five routes, not three.** The three House-signed routes are
  the ones the House calls; the two public routes are the customer/agent rail.
- **This commit does not add the public page or the installer.** The domain root
  was a placeholder at the time; the page and installer are published separately
  (see §5), and the default download URL now resolves.

---

## 2. Staging-first deploy on the switch

### 2.1 Facts established read-only

- SSH alias `thejunderground` (port 8022, `ProxyJump ks5`) lands as `debian`;
  `debian` has `NOPASSWD: ALL` sudo. The app runs as `jg`.
- Production: `User=jg`, `WorkingDirectory=/opt/junderground`,
  `JG_DATA_DIR=/var/lib/junderground`, `HOME=/var/lib/junderground`,
  `PORT=4100` (`junderground.service:9-17`). The unit allows only loopback
  ingress/egress (`:33-35`) and writes only `/var/lib/junderground` (`:36`).
- The production checkout is clean, on `master` at `0139433`, origin
  `git@github.com:jonathanferwerda/junderground.git`. Its release is in place;
  no symlink.
- Elixir 1.18.3 / Erlang OTP 27 / Mix 1.18.3 are installed. `/home/jg` has
  `.hex`, `.mix`, and the GitHub SSH key; `/home/jg` is mode 0700.
- Port 4200 is free; Caddy proxies only `/v1/*` to `127.0.0.1:4100`
  (`/etc/caddy/Caddyfile:3-4`) and serves `/var/www/thejunderground`
  (`:10`). There is no staging route.
- 36 GB free on `/`.

### 2.2 Clone and build the target commit (`MIX_ENV=prod`)

Run as `jg` so file ownership and the Hex/Mix caches match production. The path
is deliberately outside `/opt/junderground`.

```sh
ssh thejunderground
sudo -u jg -H bash -lc '
  set -euo pipefail
  STAGE=/home/jg/junderground-staging
  umask 077
  test ! -e "$STAGE"
  git clone git@github.com:jonathanferwerda/junderground.git "$STAGE"
  cd "$STAGE"
  git fetch origin working
  git checkout --detach 339068779c4c08b383add73d105332bb0c4523bc
  test "$(git rev-parse HEAD)" = 339068779c4c08b383add73d105332bb0c4523bc
  git status --porcelain
'
```

If GitHub auth as `jg` is not available, clone the production checkout
read-only and fetch the missing commit from origin (this does not write to
`/opt/junderground`):

```sh
sudo -u jg -H bash -lc '
  git clone /opt/junderground /home/jg/junderground-staging
  cd /home/jg/junderground-staging
  git fetch origin working
  git checkout --detach 339068779c4c08b383add73d105332bb0c4523bc
'
```

Build:

```sh
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /home/jg/junderground-staging
  export MIX_ENV=prod
  mix deps.get --only prod
  mix compile
  mix release --overwrite
  test -x _build/prod/rel/junderground/bin/junderground
  ls -la _build/prod/rel/junderground/releases
'
```

Expected: a `0.1.17` release directory. A stale `0.1.17` from an earlier staging
attempt is overwritten by `--overwrite`; a fresh clone has none.

### 2.3 Separate data directory, port, and environment

The staging data directory must be explicit and distinct from
`/var/lib/junderground`. `JG_DATA_DIR` is the only thing that chooses
`remote.dets` (`remote.ex:44-54`); `HOME` is not enough on its own.

```sh
sudo -u jg install -d -m 0700 /home/jg/junderground-staging/data
sudo -u jg readlink -f /home/jg/junderground-staging/data
# must not be /var/lib/junderground
```

Create `/etc/systemd/system/junderground-staging.service` (owner step). This
unit is intentionally not a copy of production: it lives under `/home/jg`, so
`ProtectHome=false`, and it never names `/var/lib/junderground`.

```ini
[Unit]
Description=junderground staging switch
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=jg
Group=jg
WorkingDirectory=/home/jg/junderground-staging
Environment=PORT=4200
Environment=JG_DATA_DIR=/home/jg/junderground-staging/data
Environment=JG_PUBLIC_URL=http://127.0.0.1:4200
Environment=HOME=/home/jg/junderground-staging/data
Environment=LANG=C.UTF-8
Environment=RELEASE_DISTRIBUTION=none
# Staging only: lets the signed smoke house register without an admin key.
Environment=JG_AUTO_APPROVE=1
# Optional; the default is the production downloads URL and the staging smoke
# only asserts the ?t= token, not the 404ing file.
# Environment=JG_REMOTE_DOWNLOAD_URL=https://thejunderground.com/downloads/JawnOS-Remote-Agent-Setup.exe

# Same TURN secret and URLs as production. systemd reads this file as root,
# so jg never needs read access to it. Never cat the file.
EnvironmentFile=/etc/junderground/turn.env
Environment="JG_TURN_URLS=turn:thejunderground.com:3478?transport=udp,turn:thejunderground.com:3478?transport=tcp,turns:thejunderground.com:5349"

ExecStart=/home/jg/junderground-staging/_build/prod/rel/junderground/bin/junderground start
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=false
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
IPAddressDeny=any
IPAddressAllow=127.0.0.1/32
IPAddressAllow=::1/128
ReadWritePaths=/home/jg/junderground-staging/data

[Install]
WantedBy=multi-user.target
```

Notes:

- `JG_TURN_URLS` above is the exact value from production's
  `/etc/systemd/system/junderground.service.d/turn.conf:3`. It is public
  routing, not a secret. `turn.env:1` supplies `JG_TURN_SECRET`; the switch
  reads only `turn_urls` and `turn_secret` (`lib/junderground/turn.ex:15-16`).
- **There is no switch-side `realm` env.** `realm` belongs to coturn's
  `/etc/turnserver.conf`; do not invent `JG_*REALM*`. Staging and production
  use the same coturn because they use the same URLs and secret.
- `IPAddressDeny=any` with loopback-only is deliberate: staging is reachable
  only from the switch itself or an SSH local forward
  (`ssh -N -L 4200:127.0.0.1:4200 thejunderground`); Caddy is not touched.
  This also means staging cannot reach an external SFU. Do not add
  `EnvironmentFile=/etc/junderground/sfu.env` unless you also add the SFU
  host allows from `sfu.conf:5-6`, and then only for a media test. The remote
  code routes do not need SFU egress.

Start and check:

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now junderground-staging.service
sudo systemctl --no-pager --full status junderground-staging.service
sudo journalctl -u junderground-staging.service -n 60 --no-pager
sudo ss -ltnp | grep -E ':4200|:4100'
sudo -u jg ls -l /home/jg/junderground-staging/data/remote.dets
```

`remote.dets` is opened at boot (`remote.ex:49-54`), so it should exist even
before the first code. Do not open it from a second process while staging is
running; DETS is single-writer. Verify its contents through the routes.

### 2.4 Teardown

After acceptance (and after copying any staging logs):

```sh
sudo systemctl disable --now junderground-staging.service
sudo -u jg rm -rf /home/jg/junderground-staging
```

Never remove `/var/lib/junderground`, `/etc/junderground/turn.env`, or the
production checkout. The staging house and `remote.dets` are disposable.

---

## 3. Route verification on staging

### 3.1 In-process suite (fast, no running server)

This proves the code and the signed/unsigned shapes, including the DETS logic,
without touching production or staging data:

```sh
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /home/jg/junderground-staging
  MIX_ENV=test mix deps.get
  MIX_ENV=test mix test test/remote_http_test.exs
'
```

`test/remote_http_test.exs` creates a temporary data dir (`:8-20`), starts its
own `Remote`, registers an approved house (`:26-33`), and covers registration,
redeem, session, cross-address refusal, one-use, expiry, pending/confirm,
unsigned refusal, and the rate budget (`:98-195`). The commit message reports
158 total tests, 0 failures; this runbook did not execute them.

### 3.2 Unauthenticated route probes (live staging)

These distinguish "new route present" from the old build's catch-all 404
(`router.ex:1034-1036`; `status_for(:missing_auth) == 401` at `:1312`,
`:not_found == 404` at `:1309`, and the fallback 422 at `:1369`):

| probe | new staging | old build |
| --- | --- | --- |
| `GET /v1/houses/smoke/remote/requests` | 401 | 404 |
| `POST /v1/houses/smoke/remote/codes` with `{}` | 401 | 404 |
| `POST /v1/houses/smoke/remote/requests/ABCD1234/confirm` with `{}` | 401 | 404 |
| `POST /v1/remote/redeem` with `{"code":"abc"}` | 422 (`bad_code`) | 404 |
| `GET /v1/remote/session?t=x` | 404 | 404 (not a discriminator) |

```sh
for u in \
  "GET  http://127.0.0.1:4200/v1/houses/smoke/remote/requests" \
  "POST http://127.0.0.1:4200/v1/houses/smoke/remote/codes {}" \
  "POST http://127.0.0.1:4200/v1/houses/smoke/remote/requests/ABCD1234/confirm {}" \
  "POST http://127.0.0.1:4200/v1/remote/redeem {\"code\":\"abc\"}"
do
  set -- $u
  method=$1; url=$2; body=${3:-}
  if [ "$method" = POST ]; then
    curl -sS -o /dev/null -w "$url %{http_code}\n" -X POST "$url" \
      -H 'content-type: application/json' -d "$body"
  else
    curl -sS -o /dev/null -w "$url %{http_code}\n" "$url"
  fi
done
```

### 3.3 Signed House calls (live staging)

The House signature is the exact message in `perl/junderground.pl:102-110` and
`lib/junderground/auth.ex:42-49`:

```
METHOD \n PATH?QUERY \n sha256_hex(body) \n timestamp \n nonce
```

Headers: `X-JG-Handle`, `X-JG-Timestamp`, `X-JG-Nonce`,
`X-JG-Signature` (base64 Ed25519). The window is 300 seconds
(`auth.ex:24`) and nonces are one-use for 300 seconds (`nonces.ex:12-30`).

Write this script to `/tmp/jg_staging_smoke.exs` (no secret in it), then run it
from the staging clone. It uses `MIX_ENV=test` so the application supervisor
does not start; it talks to the already-running staging release.

```elixir
# /tmp/jg_staging_smoke.exs
# MIX_ENV=test mix run --no-start /tmp/jg_staging_smoke.exs
{:ok, _} = Application.ensure_all_started(:inets)

defmodule Smoke do
  @base "http://127.0.0.1:4200"

  def get(path, headers \\ []) do
    url = String.to_charlist(@base <> path)
    hdrs = Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    {:ok, {{_, status, _}, _, body}} =
      :httpc.request(:get, {url, hdrs}, [timeout: 10_000], body_format: :binary)
    {status, body}
  end

  def post(path, body, headers \\ []) do
    url = String.to_charlist(@base <> path)

    hdrs =
      Enum.map(headers, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    {:ok, {{_, status, _}, _, resp}} =
      :httpc.request(
        :post,
        {url, hdrs, ~c"application/json", String.to_charlist(body)},
        [timeout: 10_000],
        body_format: :binary
      )

    {status, resp}
  end

  def signed(method, path, body, handle, priv) do
    ts = Integer.to_string(System.system_time(:second))
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    msg = Enum.join([method, path, Junderground.Canonical.sha256_hex(body), ts, nonce], "\n")
    sig = :crypto.sign(:eddsa, :none, msg, [priv, :ed25519]) |> Base.encode64()

    [
      {"x-jg-handle", handle},
      {"x-jg-timestamp", ts},
      {"x-jg-nonce", nonce},
      {"x-jg-signature", sig}
    ]
  end

  def run do
    {pub, priv} = Junderground.Keys.generate()
    handle = "smoke" <> Integer.to_string(System.unique_integer([:positive]))

    record =
      Junderground.Record.build("register", handle, pub, 1, %{"name" => "Staging smoke"})
      |> Junderground.Keys.sign_record(priv)

    {201, _} = post("/v1/houses", JSON.encode!(record))
    IO.puts("house registered: #{handle}")

    alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    code = for _ <- 1..8, into: "", do: <<Enum.random(alphabet)>>
    codes_path = "/v1/houses/#{handle}/remote/codes"

    body =
      JSON.encode!(%{
        "code" => code,
        "room" => "smoke-room",
        "pass" => "smoke-pass",
        "expires" => System.system_time(:second) + 600,
        "label" => "staging smoke"
      })

    {201, _} = post(codes_path, body, signed("POST", codes_path, body, handle, priv))
    IO.puts("code registered: #{code}")

    {200, redeemed} = post("/v1/remote/redeem", JSON.encode!(%{"code" => code}))
    %{"download" => download} = JSON.decode!(redeemed)
    token = URI.decode_query(URI.parse(download).query)["t"]
    IO.puts("redeemed; token length #{String.length(token)}")

    {200, session} = get("/v1/remote/session?t=#{token}")
    %{"room" => "smoke-room", "pass" => "smoke-pass"} = JSON.decode!(session)
    IO.puts("session fetched")

    pending_path = "/v1/houses/#{handle}/remote/requests"
    {200, pending} = get(pending_path, signed("GET", pending_path, "", handle, priv))
    %{"requests" => [request]} = JSON.decode!(pending)
    %{"code" => ^code, "label" => "staging smoke"} = request
    IO.puts("pending lists the code")

    confirm_path = "/v1/houses/#{handle}/remote/requests/#{code}/confirm"

    # The House sends and signs "{}" (v0.1.4232); the switch's read_json
    # rejects an empty body, so that is the only form that works.
    {422, _} = post(confirm_path, "", signed("POST", confirm_path, "", handle, priv))
    IO.puts("confirm rejects an empty body, as read_json requires")

    {200, _} = post(confirm_path, "{}", signed("POST", confirm_path, "{}", handle, priv))
    IO.puts("confirmed with {}")

    {200, empty} = get(pending_path, signed("GET", pending_path, "", handle, priv))
    %{"requests" => []} = JSON.decode!(empty)
    IO.puts("pending is empty after confirm")
  end
end

Smoke.run()
```

Run:

```sh
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /home/jg/junderground-staging
  MIX_ENV=test mix run --no-start /tmp/jg_staging_smoke.exs
'
```

This exercises all five routes. A pass prints a house, a code, a redeemed
token, a session with room/pass, one pending request, and an empty pending list
after confirm. It writes a new house and code into the **staging** data dir.

### 3.4 The confirm body (fixed in v0.1.4232)

- Before `v0.1.4232`, the House's `jg_remote_confirm` sent an empty body.
- The switch's `POST .../confirm` calls `read_json/1` (`router.ex:1019`), and
  `read_json` rejects empty input (`router.ex:1283-1297`), so the live Confirm
  was a 422 `bad_json` before `Auth.verify` ran, even though the switch's own
  test was green (it sends `{}`, `test/remote_http_test.exs:163`).
- The House now sends and signs the literal `{}`
  (`perl/junderground.pl:jg_remote_confirm`), and `t/520` pins it.

The staging smoke still proves both directions: the switch rejects `""` and
accepts `{}`. Do not declare acceptance until the live signed `{}` check
passes.

### 3.5 Confirm the DETS file

```sh
sudo -u jg stat -c '%n %a %U:%G %s' /home/jg/junderground-staging/data/remote.dets
sudo -u jg find /home/jg/junderground-staging/data -maxdepth 1 -name '*.dets' -printf '%f %s\n'
```

Expected: `remote.dets` exists, mode 0600-ish under the unit's `UMask=0077`,
owned by `jg`, and the other stores (`houses.dets`, `admission.dets`, …) are in
the same staging directory. If `remote.dets` is missing, the `Remote` child did
not start (check `application.ex:13` and the journal).

---

## 4. Promotion to production

### 4.1 Recommended path: promote `working` → `master`, then deploy `master`

`docs/AGENTS-landing.md:51-63` defines promotion as fast-forward only, after the
full suite, and `:59-61` says `master` must be an ancestor of `working`. The
local authority checkout is `/home/jawn/junderground`; it is clean and on
`remote-access` at `3390687`, while local `master` is `1d251da`. Run the
promoter there (it is an owner action; this runbook did not run it):

```sh
cd /home/jawn/junderground
elixir scripts/land_promote.exs --once --dry-run
elixir scripts/land_promote.exs --once
```

The script runs `mix test` in a scratch worktree at the `working` tip, then
fast-forwards `master` and pushes `working:master` unless `--no-push`
(`scripts/land_promote.exs:100-155`). Verify:

```sh
git rev-parse origin/master          # must be 339068779c4c08b383add73d105332bb0c4523bc
git --no-pager log --oneline -n 3 origin/master
```

Why this path: production then runs a commit that is on both `working` and
`master`, and the staging sha and production sha are the same, so the staging
evidence is directly applicable. Do not run the promoter from
`/opt/junderground`; that checkout is not the authority and does not own the
land queue/lock.

If promotion is refused for an unrelated suite failure and the owner chooses to
deploy the exact commit instead, deploy `3390687` detached and record that
`master` is behind. That is a deliberate exception, not the default.

### 4.2 Production preflight and capture

Run as `jg` (avoid the `debian` "dubious ownership" git error):

```sh
ssh thejunderground
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /opt/junderground
  git status --porcelain
  git rev-parse HEAD
  cat _build/prod/rel/junderground/releases/start_erl.data
'
curl -sS https://thejunderground.com/v1/meta
```

Capture the current ref and release before changing anything:

```sh
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /opt/junderground
  mkdir -p /home/jg/backups
  git rev-parse HEAD > /home/jg/backups/jg-predeploy.sha
  tar -C _build/prod/rel -czf /home/jg/backups/jg-rel-$(git rev-parse --short HEAD).tar.gz junderground
  ls -l /home/jg/backups
'
```

Do not copy `/var/lib/junderground` while the service is running. This deploy is
additive: the old code never opens `remote.dets`, and rollback does not need to
restore the data directory. If policy requires a data backup, use the house's
backup tool or stop the service first.

### 4.3 Deploy the promoted commit

```sh
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /opt/junderground
  git fetch origin master
  git checkout master
  git merge --ff-only origin/master
  test "$(git rev-parse HEAD)" = 339068779c4c08b383add73d105332bb0c4523bc
  git status --porcelain
  export MIX_ENV=prod
  mix deps.get --only prod
  mix compile
  mix release --overwrite
'
sudo systemctl restart junderground.service
sudo systemctl --no-pager --full status junderground.service
sudo journalctl -u junderground.service -n 80 --no-pager
```

If `git merge --ff-only` refuses, stop: production's `master` is not an ancestor
of the promoted tip, and force-moving it is out of scope. Do not `reset --hard`.

Wait for the port to answer before probing:

```sh
curl -sS --retry 10 --retry-connrefused --retry-delay 1 http://127.0.0.1:4100/v1/meta
sudo -u jg ls -l /var/lib/junderground/remote.dets
```

Expected: `/v1/meta` `version` is `0.1.17`, and `remote.dets` appears in
`/var/lib/junderground`. `features` still does **not** contain `remote`
(`router.ex:44-60` was not changed by this commit), so do not use `features` as
the signal.

### 4.4 Post-deploy verification

Route existence through Caddy (or loopback) without a key:

```sh
curl -sS -o /dev/null -w 'requests %{http_code}\n' \
  https://thejunderground.com/v1/houses/smoke/remote/requests

curl -sS -o /dev/null -w 'codes %{http_code}\n' -X POST \
  https://thejunderground.com/v1/houses/smoke/remote/codes \
  -H 'content-type: application/json' -d '{}'

curl -sS -o /dev/null -w 'confirm %{http_code}\n' -X POST \
  https://thejunderground.com/v1/houses/smoke/remote/requests/ABCD1234/confirm \
  -H 'content-type: application/json' -d '{}'

curl -sS -o /dev/null -w 'redeem-malformed %{http_code}\n' -X POST \
  https://thejunderground.com/v1/remote/redeem \
  -H 'content-type: application/json' -d '{"code":"abc"}'
```

Expected: `requests`/`codes`/`confirm` 401, `redeem-malformed` 422. The old
build returns 404 for all of them.

Then verify the write path that matters:

1. **House Generate** (owner/operator): open an appointment → Connect → Remote
   access → **Generate code**. The House chain is `action_9307`
   (`manager_misc2.pm:1355`) → `jg_room_register` (`:1383`, `POST /v1/rooms`)
   → `jg_room_pass` (`:1387`) → `jg_remote_register` (`:1399`). A returned code
   proves `POST /v1/rooms` still 201s and the code route accepts the signed
   payload. Do not use a customer's key for a raw probe.
2. `GET /v1/houses/<known-handle>` still 200s and the directory count is
   unchanged.
3. The staging smoke (§3.3) against production is optional and would require an
   approved test house; it is not necessary if Generate works.

### 4.5 Rollback

Two supported paths; both keep `/var/lib/junderground` (including
`remote.dets`) untouched.

**A. Git ref and rebuild** (cleanest, slower):

```sh
sudo systemctl stop junderground.service
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /opt/junderground
  git checkout --detach 013943318ac6659fbe47264b087167ebc8032c56
  export MIX_ENV=prod
  mix deps.get --only prod
  mix compile
  mix release --overwrite
'
sudo systemctl start junderground.service
```

**B. Restore the saved release tarball** (fast; keeps the failed release for
inspection):

```sh
sudo systemctl stop junderground.service
sudo -u jg -H bash -lc '
  set -euo pipefail
  cd /opt/junderground/_build/prod/rel
  mv junderground junderground.failed.$(date +%s)
  tar -xzf /home/jg/backups/jg-rel-0139433.tar.gz
'
sudo systemctl start junderground.service
```

Verify rollback: `/v1/meta` `version` is `0.1.16`, the House remote probes are
404 again, and a known house `GET` is 200. Do not delete `remote.dets`; the old
code ignores it, and a later forward deploy can reuse it (or start fresh, since
the staging data was separate).

### 4.6 Trusted proxy and the rollback kit

**Trusted proxy.** Caddy is the only public door and the switch listens on
loopback. `router.ex:29` runs `plug(:forwarded_ip)` after `Plug.Logger` and
before `:match`; `router.ex:1049-1090` rewrites `conn.remote_ip` from
`X-Forwarded-For` **only when the peer is loopback**, taking the **rightmost**
entry — the hop Caddy appended. A non-loopback peer's header is ignored, and an
absent or unparseable value leaves the socket address in place, so the redeem
budget and the same-address session check still key on a real address.
`Plug.RewriteOn` was rejected because it takes the **leftmost** value, which the
client supplies itself. `test/remote_http_test.exs:215` (per-forwarded-IP
budget), `:224` (same-address binding), `:235` (IPv6) and `:249` (non-loopback
header ignored) pin the rule. Caddy sets `X-Forwarded-For` by default, so no
Caddyfile change was needed. **Caution:** another proxy in front of Caddy (e.g.
Cloudflare) changes the rightmost hop; add it with its own trusted-proxy/header
handling rather than assuming this rule still holds.

**Rollback kit.** §4.2 captured `/home/jg/backups/jg-predeploy.sha` and
`/home/jg/backups/jg-rel-<short>.tar.gz` before the trusted-proxy deploy. The
help deploy captured `26dc52fe9070dcd245aba85ccd7f9c033b6d9b21` in
`/home/jg/junderground-last-good.sha` and the matching release tarball in
`/home/jg/junderground-release-26dc52fe9070dcd245aba85ccd7f9c033b6d9b21.tar.gz`.
Roll back with either §4.5 path (B restores that tarball into
`_build/prod/rel`). `remote.dets` and `help.dets` are additive and are **not**
restored.

---

### 4.7 Customer-initiated help (`0502c51`)

This landing reverses the direction: the installed agent mints, the House
redeems.

- `POST /v1/remote/help` is anonymous and rate limited per caller address. It
  returns the one-use code, the switch-owned waiting room, and the agent grant.
  **Never print or log `code`, `agent_pass` or the grant in the WebSocket URL.**
  Probe only the shape (presence of keys, code alphabet, `wss` scheme), not the
  values.
- `POST /v1/remote/help/redeem` is House-signed. It requires an approved, live
  House, consumes the code once, and returns the viewer grant plus the House's
  display name. A live redeem needs a House key; if the operator cannot supply
  one, leave that probe to the House agent.
- The waiting room belongs to the switch's own unlisted `help` directory entry
  (`JG_HELP_HANDLE`, default `help`), signed by `data/server.key`. `Help` stores
  only code, room, agent `jti` and expiries in `help.dets`. Code lifetime is five
  minutes; room, agent and viewer lifetime is ten. The agent grant is spent by
  its first WebSocket join; every grant's `jti` is revocable through `Rooms`.
- If `JG_HELP_HANDLE` is already owned by a different key, the switch logs one
  warning at boot and mint answers `403 not_admitted`; it never claims the
  handle.

Health after the restart (all three are key-free):

```sh
curl -sS -o /dev/null -w 'meta %{http_code}\n' https://thejunderground.com/v1/meta
curl -sS -o /dev/null -w 'dev %{http_code}\n' https://thejunderground.com/v1/houses/dev
# Mint shape only; pipe the body straight into a check that does not echo it.
```

---

## 5. House-side acceptance checklist

Run this after production is on the promoted sha (`26dc52f` or later); each item names the source that must
be true. "Owner step" means it cannot be proven from this read-only inspection.

| # | Check | Source / evidence | Status |
| --- | --- | --- | --- |
| 1 | Generate reaches the code-register call | `action_9307` at `manager_misc2.pm:1355`; `jg_room_register` `:1383`; `jg_remote_register` `:1399`; route `Routes/manager_misc2.pm:60` | Owner/operator: Generate returns an 8-char code |
| 2 | The pending poll stops 404ing | `action_9308` `manager_misc2.pm:1474`; `jg_remote_pending` `:1502`; `perl/junderground.pl:405-410` | Owner/operator: Waiting list shows a redeemed code; a direct signed `GET .../remote/requests` is 200 |
| 3 | The new House logging names any failure | Landed as `v0.1.4230` after this draft: `jg_log_failure` in `perl/junderground.pl` and three step lines in `action_9307`; `t/520` pins it. A House older than that still hides the switch error. | Operator: a failed Generate names the method/path/http/error code in `~/manager.log` |
| 4 | A test customer redeems a code and fetches `/v1/remote/session` | `router.ex:982-1006`; `remote.ex:98-184`; `docs/help/remote-access.md:16-18` | Staging smoke passes; the public page and installer are now published (item 8) |
| 5 | Confirm works with the House's actual payload | Fixed in `v0.1.4232`: House sends and signs `{}`; `t/520` pins it. The switch rejects `""` (`router.ex:1283-1287`). | Staging smoke: empty rejected, `{}` accepted; owner: live Confirm joins |
| 6 | Confirm joins the room and opens the viewer | `action_9309` `manager_misc2.pm:1531`; `jg_join` `:1578`; reply `:1594-1595` | Owner/operator: Confirm joins and the viewer opens |
| 7 | TURN still reaches the agent | `/v1/meta` `turn.urls` (`router.ex:73-76`); `Turn.credentials` (`lib/junderground/turn.ex:14-40`); room grant `ice_servers` (`lib/junderground/rooms.ex:245`) | Owner/operator: a real media session uses the same TURN URLs/secret; realm stays coturn-side |
| 8 | The public customer door exists | `https://thejunderground.com/` has the Remote desktop card, the `/remote` code form and `/downloads/JawnOS-Remote-Agent-Setup.exe`; `jawnos.ca` links to `/remote` | **Published**; installer unsigned (CA cert pending) |

**Public page and installer (published).** `3390687` is the switch API; the
customer front door is published separately:

- `https://thejunderground.com/` has a **Remote desktop** card linking to
  `/remote`, a dependency-free code-entry page that POSTs `/v1/remote/redeem`
  and saves the download as `JawnOS-Remote-Agent-<token>.exe`.
- `/downloads/JawnOS-Remote-Agent-Setup.exe` is published (Inno build of the
  v0.1.4230 agent/launcher) and matches the default `JG_REMOTE_DOWNLOAD_URL`.
- `jawnos.ca` links to `/remote` from its nav, hero and remote-agent card.
- The installer is **unsigned** (only the test cert exists on the build VM), so
  SmartScreen warns until a CA-issued OV/EV certificate signs it.

**Logging gap.** Before `v0.1.4230`, a failed Generate
shows the switch's error to the operator in the JSON reply, but
`~/manager.log` does not name it. For a staging-first deploy that is especially
unhelpful: the first failure ("the switch did not register the code") looks like
a UI error, not a route 404. Land the logging change before acceptance, or make
the operator read the network response.

**Proxy/address check.** Fixed in `26dc52f`: `router.ex:29` runs `:forwarded_ip`
and `router.ex:1049-1090` rewrites `conn.remote_ip` from the **rightmost**
`X-Forwarded-For` hop only when the peer is loopback (Caddy); a non-loopback
header is ignored. The staging smoke still talks to loopback, so it exercises the
direct path, not Caddy's header. See §4.6.

---

## 6. Risks

| Risk | Why it matters | Mitigation / check |
| --- | --- | --- |
| **Public door / installer** | The homepage, `/remote` form and installer are published; the installer is **unsigned** (test cert only), so SmartScreen warns. | Sign with a CA-issued OV/EV certificate for trust; keep the page and installer in sync with `JG_REMOTE_DOWNLOAD_URL`. |
| **Proxy/client IP** | Fixed in `26dc52f`: `router.ex:29` runs `:forwarded_ip`, which trusts `X-Forwarded-For` only from a loopback peer and takes the rightmost (Caddy's) hop, so the redeem budget and same-address check key on the real client. | If another proxy (e.g. Cloudflare) is placed in front of Caddy, the rightmost hop becomes that proxy's address; add trusted-proxy handling. See §4.6. |
| **House confirm body** | Fixed in `v0.1.4232` (House sends `{}`); a House older than that still 422s live while its suite is green. | Deploy the House at or after `v0.1.4232`; §3.4. |
| **DETS schema / one writer** | `remote.dets` is a `:set` with `{:code, code}` and `{:token, token}` keys and string-keyed maps (`remote.ex:20-28`, `:72-86`, `:131-143`). There is no schema version or migration; old rows without new fields would hit `prune`/`pending` assumptions. DETS is single-writer. | Start production empty; never point staging at `/var/lib/junderground`; if a future schema change lands, add a versioned key or migration and test an old row. |
| **Two releases sharing a data dir** | Two BEAMs opening the same `remote.dets` corrupt it; `Remote.init` closes and reopens the named table (`remote.ex:47-54`). | Staging's `JG_DATA_DIR` is `/home/jg/junderground-staging/data`; verify with `readlink -f` and `readlink -f /var/lib/junderground` are different. Never copy one machine's DETS onto another. |
| **Auth/clock window** | Signed calls are ±300 s (`auth.ex:24`); nonces are 300 s (`nonces.ex:12-30`); code expiry must be `> now` and `<= now + 8h` (`remote.ex:279-283`). A House clock off by >5 min makes every signed call `stale_timestamp`; a House clock ahead can make `expires` already in the past at the switch. | Check `timedatectl`/`chronyc tracking` on the House and switch before acceptance. The switch and House are different hosts; staging on the switch does not test the House clock. |
| **Route surface grew publicly** | Five routes, two public (`/v1/remote/redeem`, `/v1/remote/session`), exposed by Caddy's `/v1/*` catch-all. Redeem is unauthenticated; session is a bearer token in the query string. | Accept by design; confirm Caddy access logs do not retain `?t=` (there is no `log` directive in `Caddyfile:1-16`, but Caddy's default journal logging should be checked). Do not log the token in the switch. |
| **Version is not a build id** | `1d251da` and `3390687` both report `0.1.17`; the release dir name and `/v1/meta` cannot distinguish them. | Always record and compare the git sha; use route probes after restart. |
| **In-place release / rollback** | There is no symlink. `mix release --overwrite` replaces the release in place, and the unit's `ExecStart` path is fixed. | Save the pre-deploy release tarball and sha (§4.2); roll back by tarball or git ref (§4.5). |

**Biggest risk.** The customer door is published, but the installer is
**unsigned** (only the test cert exists on the build VM), so SmartScreen warns
"unknown publisher". A CA-issued OV/EV code-signing certificate is the real fix;
signing with the test cert proves the path but not trust. (The House's Confirm
body was fixed in `v0.1.4232`; deploy the House at or after it.)

---

## 7. Owner steps / what this draft could not verify

- Full `mix test` on `3390687` (the commit message reports 158 tests, 0
  failures; this runbook did not run it).
- GitHub auth as `jg` for a fresh clone (`/home/jg/.ssh/id_ed25519` exists; the
  production checkout already fetches from the same origin).
- coturn's `realm` value (the file `/etc/turnserver.conf` is root:turnserver
  0640 and contains the shared secret; it was not read).
- Caddy's access-log retention of `?t=` tokens.
- The customer page and installer are published; signing the installer with a
  CA-issued certificate remains the trust step.
- The logging change: landed on `working` as `v0.1.4230` after this draft was
  written; it is not part of the switch commit `3390687`, so deploy the House at
  or after `v0.1.4230` to see switch errors in `~/manager.log`.

