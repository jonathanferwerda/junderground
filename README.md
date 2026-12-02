# junderground

A headless switch for houses that run jawnos: a **signed directory** of who a
house is and where it can be reached, plus **short-lived room grants** for
WebRTC calls between houses, communities, clubs, teams and projects.

It is a separate service. It does not run jawnos. It carries no PSTN,
emergency-calling or carrier obligations — the media it will broker is chat-room
class (house-to-house and community calls), not a telephone system.

> Status: **v0.1.17** — the directory, the record chain, administrator approval
> and probation, crest-bound identity, partial construct dials, peer onboarding
> for other jundergrounds, presence and house-side relationship grading,
> citizen/resident/guest room roles, resident passes, room tickets (bound and
> bearer), rentals with guest windows and a fee quote, private rooms, grants,
> revocations, TURN credentials, the room signaling WebSocket, the public feed,
> the HTTP API and the **SFU control plane** (LiveKit join tokens, health cache,
> revocation and a 30-second reconciler) are implemented and tested (116 tests).
> Media still never enters the Elixir process; a LiveKit and coturn deployment
> is the operator's next step, not part of this repository. See `docs/SFU.md`
> for the media design, `docs/API.md` for the contract, `docs/CHAT-ADMIN.md` for
> the administrator's screen, and the boundary below.

## Why it exists

Twilio's Programmable Voice bundles three jobs: signaling/directory, media, and
PSTN interconnect. This project owns the first two. The third — a phone number
and termination onto the phone network — is deliberately out of scope; a caller
on the legacy phone network cannot reach this switch, by design.

The directory is **signed, not authoritative**: every write is a house-signed
record, so a switch cannot impersonate a house, and a house can move to another
junderground by publishing the next record there. Many jundergrounds can mirror
the same records without consensus.

**A record is not an admission.** Registering creates a `pending` entry;
an administrator — or an approval agent holding an admin crest key — approves
it, may put it on probation, and can suspend or ban it. Probation is real:
short grants, audio only, no recording, no new rooms. Reports from other houses
land in the same queue.

**Crests are the identity.** The record's signing key is the crest key, and a
crest block may bind it to the crest uuid and name jawnos already knows.

**Other jundergrounds are peers, not houses.** A peer registers with its own
signed record and goes through the same admission states; only an approved peer
may mirror records in, and probation is read-only.

**Relationships stay in the house.** The switch publishes a room's roster; the
house grades it against its own people list and blacklist and decides whether to
flag the room before opening. The switch never receives the graph.

**A dial is partial.** A construct that is not named is a wildcard, not a
default: `event=christmas` alone is the universal Christmas room, while a
three-construct dial names one show. A room matches when its scope sits inside
the viewer's dial.

**Tickets are bound or bearer.** A private ticket names one person; an event
ticket carries a use count and is sold in the store; a rental window decides
when the room is open and caps every ticket at its end. A private conversation
is a `direct` room and a visit to a house is a ticket-bound room.

**Rooms use the house's privilege shape.** The citizen signed the rental, residents
(band, manager, publicist, entourage) hold free passes, and guests buy tickets
for the guest window the citizen chose inside the rental. The switch's flat fee
falls as a room gets more specific; the renter's guest price is recorded, and the
store charges it.

**A chain of jundergrounds can re-serve one feed.** `/v1/feed` carries signed
room and rental records, so any peer can cache and relay it; a client verifies
authorship, not the relay.

**Citizen tickets are not room tickets.** A citizen ticket is jawnos' delegated
login to a relationship's manager (the parent, the POA, the fingerprint); a room
ticket only admits someone to a room. The switch never learns who has delegated
access to whose manager.

**Rooms are dialled by social construct.** The eleven kinds and defaults are
copied from jawnos `gb.pl`, and the channel id is the same tuple the Mail app
uses, so a dial names the same room on both sides.

## Quick start

```sh
mix deps.get
mix test
PORT=4100 mix run --no-halt
curl -s localhost:4100/v1/meta | jq
```

The switch generates its Ed25519 identity on first boot at
`data/server.key` (0600) and advertises the public half from `/v1/meta`.

### Help and agent tooling

Tier 1 is hand-written operator/integrator help under `docs/help/`. Tier 2 is
generated from the tree and never hand-maintained: `docs/AGENT-INDEX.md` is the
compact index, and the three scripts read the source with
`Code.string_to_quoted/2` so they work even when the project does not compile.
They never boot the application or open DETS.

```sh
elixir scripts/where.exs Rooms.grant          # file:line for a module, function, route, setting, error, doc or test
elixir scripts/where.exs --outline lib/junderground/router.ex
elixir scripts/agent_help.exs rooms           # tier-2 brief: sources, routes, stores, settings, api, errors, tests, docs
elixir scripts/help_audit.exs                 # tier-1 bindings and route coverage; --strict also fails warnings
```

### Landing and promotion

`master` is the stable branch; `working` is the integration trunk. Work on a
branch from `working`, commit, then queue it:

```sh
elixir scripts/land_enqueue.exs --trunk working --wait
```

The authority drains the queue with `elixir scripts/land_coordinator.exs --once`
(rebases in a scratch worktree, runs the suite once, fast-forwards `working`)
and promotes with `elixir scripts/land_promote.exs --once` (full suite, then a
fast-forward of `master`). `land_status.exs` shows the queue, and
`--refused --check` is the monitor's signal. `--no-push` keeps both scripts
local. The full workflow is `docs/AGENTS-landing.md`.

### Configuration

| Env | Default | Meaning |
| --- | --- | --- |
| `PORT` | `4100` | HTTP port |
| `JG_DATA_DIR` | `data` | DETS files and the server key |
| `JG_PUBLIC_URL` | `http://localhost:4100` | `iss` on grants |
| `JG_GRANT_TTL` | `900` | Grant lifetime, seconds |
| `JG_LANGUAGE` | `en` | Default language for the lexicon and room names |
| `JG_ADMIN_KEYS` | empty | Comma-separated admin crest public keys |
| `JG_AUTO_APPROVE` | off | `1` approves every registration (development only) |
| `JG_TURN_URLS` | empty | Comma-separated coturn URLs |
| `JG_TURN_SECRET` | none | coturn `use-auth-secret` shared secret |
| `JG_SFU_URL` | none | Public `wss://` base for LiveKit; a path is kept (`wss://host/sfu`) |
| `JG_SFU_KEY` | none | LiveKit API key, also the JWT `iss` |
| `JG_SFU_SECRET` | none | LiveKit API secret; also names the opaque room |
| `JG_SFU_THRESHOLD` | `5` | Live sockets at which a room becomes `sfu` |
| `JG_SFU_TOKEN_TTL` | `300` | Join-token lifetime ceiling, seconds |
| `JG_SFU_TRANSPORT` | none | SFU client transport override (development) |
| `JG_WS_IDLE_TIMEOUT` | `120000` | WebSocket idle timeout, milliseconds |
| `JG_REMOTE_DOWNLOAD_URL` | thejunderground.com downloads | Download URL the public page hands out after a code is spent |
| `JG_HELP_HANDLE` | `help` | Switch-owned handle that owns the customer-initiated help waiting rooms |
| `JG_RENT_BASE_FEE` | `0` | Base rental fee, in the quote currency |
| `JG_RENT_CURRENCY` | `CAD` | Currency label in a rental quote |
| `JG_RENT_BLOCK_SECONDS` | `14400` | Seconds in one rental block |
| `JG_RENT_RATE_PERCENT` | `100,50,25` | Fee percentage by room specificity |

## What works / what does not

| Piece | State |
| --- | --- |
| Canonical JSON + Ed25519 records | done |
| House registration, re-route, key rotation, tombstone | done |
| Directory lookup, history, global feed, mirroring | done |
| Signed request auth (timestamp + nonce + body hash) | done |
| Administrator approval, probation, suspension, audit log | done |
| Peer onboarding for other jundergrounds | done |
| Presence roster and house-side relationship grading | done |
| Room tickets (bound and bearer), direct/private rooms | done |
| Room rentals, guest windows, tickets clamped to a window | done |
| Rental door: 5-minute notice, 1-minute close, eviction at start | done |
| Canonical room names across languages (lexicon + room aliases) | done |
| Citizen broadcast: many announced streams over one connection | done |
| Room signaling relay (offer/answer/ICE/video/broadcast on a grant socket) | done |
| Citizen/resident/guest roles and free resident passes | done |
| Switch rental fee quote and the renter's guest price | done |
| Public feed for chaining jundergrounds | done |
| Agent review endpoint and instant suspension (epoch) | done |
| Abuse reports and the admin/agent queue | done |
| Crest binding (crest key = signing key) | done |
| Rooms keyed by the Mail app's construct dial | done |
| Room records, admission policy, grants, revocation | done |
| Time-limited TURN credentials | done |
| SFU token adapter (LiveKit), health cache, revocation reconciler | done |
| TLS, rate limiting, metrics | not yet (run behind a proxy) |
| LiveKit and coturn deployment, media tests against a real server | not yet (operator step) |
| PSTN, DID, 911, recording of phone calls | out of scope |

## Layout

```
lib/junderground/
  canonical.ex   canonical JSON, byte-compatible with jawnos' Perl signer
  keys.ex        Ed25519 over canonical JSON
  record.ex      house record schema and chain rules
  directory.ex   append-only DETS store, feed and mirroring
  rooms.ex       room records, construct dials, grants, tickets, revocation
  rentals.ex     signed time windows and the event schedule
  constructs.ex  the eleven social constructs and the channel tuple
  admission.ex   pending / approved / probation / suspended / rejected / banned
  peers.ex       other jundergrounds, peer-signed mirror requests
  presence.ex    who is in a room (no relationship data)
  relationships.ex  the house-side room grading rule
  admin.ex       administrator (or approval agent) signed requests
  token.ex       JG1 capability tokens
  turn.ex        coturn credentials
  sfu.ex         mesh/SFU decision and the opaque room name
  sfu/token.ex  LiveKit HS256 join tokens
  sfu/health.ex the cached 30-second probe
  sfu/client.ex RemoveParticipant / ListParticipants over Twirp
  sfu/local.ex  the private grant and opaque-room map (data/sfu.dets)
  sfu/reconciler.ex  the 30-second participant sweep
  auth.ex        signed-request verification
  server_key.ex  the switch's own identity
  router.ex      the /v1 HTTP surface
docs/API.md      the API sketch and boundary
docs/CHAT-ADMIN.md  the administrator's screen in the chat app
docs/SFU.md      the media-plane design
docs/help/       tier-1 operator/integrator help (one file per topic)
docs/AGENT-INDEX.md  generated tier-2 index; do not edit by hand
scripts/jg_index.exs  shared AST + Markdown index (no app boot)
scripts/where.exs     the locator: module, function, route, setting, error, doc, test
scripts/agent_help.exs  the tier-2 brief and index generator
scripts/help_audit.exs  the tier-1 help audit
scripts/land_lib.exs     shared queue, lock and scratch-worktree plumbing
scripts/land_enqueue.exs queue a committed branch for working
scripts/land_coordinator.exs  drain the queue (authority)
scripts/land_status.exs  queue and verdicts
scripts/land_promote.exs fast-forward master from working after the full suite
docs/AGENTS-landing.md  the landing and promotion runbook
```

## Interop with jawnos

The signed bytes are the same convention jawnos already uses for crests
(`subs::crest_sign_record`: `JSON::PP->new->canonical(1)` over the record without
`sig`, then raw Ed25519). That is verified in both directions:

- a record signed by the Perl signer verifies here, byte for byte
  (`test/record_test.exs`);
- a record signed here verifies in Perl (run during development; see
  `docs/API.md`).

## Next

1. TLS in front of the listener and per-house rate limits.
2. Signaling: a WebSocket room channel, ICE config from the grant.
3. coturn deployment and the TURN fallback path.
4. Deploy LiveKit and coturn, then exercise the SFU path with a real media
   server (the adapter and its control plane are built).
5. The jawnos client: verify a record, dial by construct, grade the roster,
   join a room, and let the call bot be a room participant.
6. The Chat app's Underground section, per `docs/CHAT-ADMIN.md`.
7. The jawnos dial must adopt the partial-scope rule in `Constructs`.
8. Rename the jawnos "citizen ticket" label to **citizen pass** in the UI.

## License

BSD 2-Clause. See [LICENSE](LICENSE). The same terms as jawnos.
