---
id: remote-access
title: Remote access codes
summary: How a house issues a one-use code, how the switch spends it for a download, and how the house confirms the session.
sources: lib/junderground/remote.ex, lib/junderground/router.ex
routes: POST /v1/houses/:handle/remote/codes; POST /v1/remote/redeem; GET /v1/remote/session; GET /v1/houses/:handle/remote/requests; POST /v1/houses/:handle/remote/requests/:code/confirm
settings: remote_download_url
stores: remote.dets
errors: bad_code; bad_expires; bad_field; bad_handle; bad_label; rate_limited; not_found; expired; forbidden
related: rooms-and-grants; tickets-and-rentals; signaling-and-sfu
verified: 2026-12-01
---

# Remote access codes

A house hands a person with no JawnOS a one-use code instead of a public address. The house mints a room pass and registers the code beside it with `POST /v1/houses/:handle/remote/codes`, over its signed rail; the switch stores the code, room, pass, expiry and label in `remote.dets`, and never hands any of it to a browser. A code is eight upper-case letters or digits and is good once.

The public page spends the code with `POST /v1/remote/redeem`. The switch checks the format, a per-address rate budget, the expiry and the one-use flag, then answers `{ "ok": true, "download": "...?t=<token>", "expires": ... }`; the browser never receives the room or the pass. The downloaded agent fetches its session with `GET /v1/remote/session?t=<token>`, which answers only to the same address that spent the code, and returns the room and pass. The token is short-lived, and the house revokes the pass when the agent's hello arrives.

While the session waits, the house collects it over its signed rail with `GET /v1/houses/:handle/remote/requests`, which lists the code, room, label and when it was redeemed, never the pass. `POST /v1/houses/:handle/remote/requests/:code/confirm` marks it confirmed once the house has joined the room. The house itself never listens publicly: the switch is the ingress, not the viewer, and it never holds a house key.
