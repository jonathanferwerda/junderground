---
id: remote-access
title: Remote access codes
summary: How a house issues a one-use code, how the switch spends it for a download, and how the house confirms the session; and the customer-initiated help flow.
sources: lib/junderground/remote.ex, lib/junderground/help.ex, lib/junderground/router.ex
routes: POST /v1/houses/:handle/remote/codes; POST /v1/remote/redeem; GET /v1/remote/session; GET /v1/houses/:handle/remote/requests; POST /v1/houses/:handle/remote/requests/:code/confirm; POST /v1/remote/help; POST /v1/remote/help/redeem
settings: remote_download_url; help_handle
stores: remote.dets; help.dets
errors: bad_code; bad_expires; bad_field; bad_handle; bad_label; rate_limited; not_found; expired; forbidden; not_admitted; bad_signature
related: rooms-and-grants; tickets-and-rentals; signaling-and-sfu
verified: 2026-12-02
---

# Remote access codes

A house hands a person with no JawnOS a one-use code instead of a public address. The house mints a room pass and registers the code beside it with `POST /v1/houses/:handle/remote/codes`, over its signed rail; the switch stores the code, room, pass, expiry and label in `remote.dets`, and never hands any of it to a browser. A code is eight upper-case letters or digits and is good once.

The public page spends the code with `POST /v1/remote/redeem`. The switch checks the format, a per-address rate budget, the expiry and the one-use flag, then answers `{ "ok": true, "download": "...?t=<token>", "expires": ... }`; the browser never receives the room or the pass. The downloaded agent fetches its session with `GET /v1/remote/session?t=<token>`, which answers only to the same address that spent the code, and returns the room and pass. The token is short-lived, and the house revokes the pass when the agent's hello arrives.

While the session waits, the house collects it over its signed rail with `GET /v1/houses/:handle/remote/requests`, which lists the code, room, label and when it was redeemed, never the pass. `POST /v1/houses/:handle/remote/requests/:code/confirm` marks it confirmed once the house has joined the room. The house itself never listens publicly: the switch is the ingress, not the viewer, and it never holds a house key.

## Customer-initiated help

The reverse direction starts at the installed agent. `POST /v1/remote/help` is anonymous and rate limited per caller address (ten in ten minutes). It mints an eight-character `A-Z0-9` code, a switch-owned waiting room with `policy: invite`, `advertised: no` and a ten-minute expiry, and a one-use agent grant. It answers `{ "ok": true, "code": "...", "room": "<handle>/<room>", "agent_ws": "wss://.../v1/rooms/<handle>/<room>/ws?grant=...", "agent_pass": "...", "expires": ..., "handle": "<help_handle>" }`. The pass is an agent credential: never log it. No viewer exists yet and nothing is captured at the switch.

The customer reads the code to an operator. The operator's approved House spends it with `POST /v1/remote/help/redeem`, signed exactly like every other House request, body `{ "code": "..." }`. The switch checks the signature and the live directory record, requires an `approved` House, and consumes the code atomically (five-minute code lifetime, one use). It answers `{ "ok": true, "handle": "<house_handle>", "name": "<house_display_name>", "room": "<handle>/<room>", "viewer_ws": "wss://...", "grant": "...", "expires": ... }`. The viewer grant is subject to the House and carries its directory name, so the agent can show "Allow remote control from <House>"; the join, `hello` and `leave` frames carry that `name` too. Bad or used codes are `not_found`, an expired code is `expired`, a pending or stopped House is `not_admitted`, a bad signature is `bad_signature`, and the address budget answers `rate_limited`.

The agent grant is spent by its first WebSocket join and is revocable by its `jti` through the same room store; the room and both grants end with the ten-minute session. The switch remains a signaling relay: it stores no screen, input, SDP or House private key, and it never needs the customer's address.
