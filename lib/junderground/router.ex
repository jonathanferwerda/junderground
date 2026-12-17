defmodule Junderground.Router do
  @moduledoc """
  The headless HTTP surface. Every write is a signed record; reads are public,
  owner-only, or administrator-only. See `docs/API.md` for the contract.
  """

  use Plug.Router

  alias Junderground.{
    Admin,
    Admission,
    Applications,
    Auth,
    Constructs,
    Directory,
    FirstContact,
    Help,
    Lexicon,
    Peers,
    Presence,
    Rentals,
    Rooms,
    Sfu,
    Turn
  }

  alias Junderground.Remote

  plug(Plug.RequestId)
  plug(Plug.Logger, log: :debug)
  plug(:forwarded_ip)
  plug(:match)
  plug(:dispatch)

  @max_body 1_000_000
  @default_limit 100
  @max_limit 500

  # ---- meta and the dial ------------------------------------------------

  get "/v1/meta" do
    sfu_available = Sfu.available?()

    json(conn, 200, %{
      "name" => "junderground",
      "version" => Junderground.version(),
      "pubkey" => Junderground.ServerKey.public_b64(),
      "public_url" => Application.get_env(:junderground, :public_url, "http://localhost:4100"),
      "issued" => System.system_time(:second),
      "houses" => Directory.count(),
      "max_skew" => Auth.max_skew(),
      "language" => Lexicon.language(),
      "languages" => Lexicon.languages(),
      "features" =>
        [
          "signed-records",
          "room-grants",
          "turn-credentials",
          "admission",
          "crest",
          "constructs",
          "peers",
          "presence",
          "tickets",
          "rentals",
          "passes",
          "lexicon",
          "applications"
        ] ++ if(sfu_available, do: ["sfu"], else: []),
      "peers" => peer_count(),
      "admission" => %{
        "requires_approval" => not Application.get_env(:junderground, :auto_approve, false),
        "statuses" => Admission.statuses(),
        "admins" => Admin.count()
      },
      "constructs" => Constructs.suggestions(),
      "turn" => %{
        "urls" => Application.get_env(:junderground, :turn_urls, []),
        "ttl" => 600
      },
      "sfu" => Sfu.meta(sfu_available)
    })
  end

  get "/v1/constructs" do
    json(conn, 200, %{"kinds" => Constructs.kinds(), "suggestions" => Constructs.suggestions()})
  end

  get "/v1/lexicon" do
    json(conn, 200, %{"lexicon" => Lexicon.all()})
  end

  get "/v1/dial" do
    conn = Plug.Conn.fetch_query_params(conn)
    params = conn.query_params
    {:ok, dial} = Constructs.normalize(Map.take(params, Constructs.names()))
    {canonical, unknown} = Lexicon.scope_detail(dial)
    {:ok, heads} = Rooms.dial(canonical)

    rooms =
      heads
      |> Enum.filter(& &1["advertised"])
      |> Enum.filter(&Admission.admitted?(&1["record"]["handle"]))
      |> Enum.map(&room_meta/1)

    # `dial` is the room's identity and never changes with a language;
    # `names` is the same scope in the administrator's words. A value the
    # lexicon does not know comes back in `unknown` so the house can translate
    # it before the next dial - that is how two houses of different languages
    # find the same new room.
    json(conn, 200, %{
      "dial" => canonical,
      "names" => Lexicon.names(canonical),
      "unknown" => unknown,
      "language" => Lexicon.language(),
      "rooms" => rooms
    })
  end

  get "/v1/rental_quote" do
    conn = Plug.Conn.fetch_query_params(conn)
    params = conn.query_params
    {:ok, scope} = Constructs.normalize(Map.take(params, Constructs.names()))
    blocks = params["blocks"] |> int_param(1) |> max(1)

    if map_size(scope) == 0 do
      fail(conn, :bad_scope)
    else
      json(conn, 200, Rentals.quote(scope, blocks))
    end
  end

  get "/v1/feed" do
    {:ok, heads} = Rooms.advertised()
    {:ok, peers} = if Process.whereis(Peers), do: Peers.list(), else: {:ok, []}

    rooms =
      heads
      |> Enum.filter(&Admission.admitted?(&1["record"]["handle"]))
      |> Enum.map(fn head ->
        {:ok, rentals} = Rentals.list(head["record"]["handle"], head["record"]["room"])

        %{
          "record" => head["record"],
          "room" => room_meta(head),
          "rentals" => rentals
        }
      end)

    json(conn, 200, %{
      "served_by" => Junderground.ServerKey.public_b64(),
      "generated_at" => System.system_time(:second),
      "rooms" => rooms,
      "peers" => peers
    })
  end

  # ---- other jundergrounds ---------------------------------------------

  post "/v1/peers" do
    with :ok <- FirstContact.allow(client_ip(conn)) do
      case read_json(conn) do
        {:ok, conn, _raw, record} ->
          case Peers.register(record) do
            {:ok, info} ->
              json(conn, 201, %{"ok" => true, "id" => info.id, "status" => info.status})

            {:error, reason} ->
              fail(conn, reason)
          end

        {:error, conn, reason} ->
          fail(conn, reason)
      end
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/peers" do
    {:ok, peers} = Peers.list()
    json(conn, 200, %{"peers" => peers})
  end

  get "/v1/peers/:id" do
    case Peers.get(id) do
      {:ok, peer} ->
        if peer["status"] in ["approved", "probation"] do
          json(conn, 200, %{
            "id" => peer["id"],
            "name" => peer["record"]["name"],
            "url" => peer["record"]["url"],
            "pubkey" => peer["record"]["pubkey"],
            "status" => peer["status"]
          })
        else
          fail(conn, :not_found)
        end

      _ ->
        fail(conn, :not_found)
    end
  end

  # ---- house records ---------------------------------------------------

  post "/v1/houses" do
    with :ok <- FirstContact.allow(client_ip(conn)) do
      case read_json(conn) do
        {:ok, conn, _raw, record} ->
          case Directory.register(record) do
            {:ok, :unchanged} ->
              json(conn, 200, %{"ok" => true, "unchanged" => true, "handle" => record["handle"]})

            {:ok, info} ->
              admission = admission_view(record["handle"], true)

              json(conn, 201, %{
                "ok" => true,
                "handle" => info.handle,
                "seq" => info.seq,
                "admission" => admission
              })

            {:error, reason} ->
              fail(conn, reason)
          end

        {:error, conn, reason} ->
          fail(conn, reason)
      end
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/houses/:handle/records" do
    case read_json(conn) do
      {:ok, conn, raw, record} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- same_handle(requester, handle),
             :ok <- record_handle(record, handle),
             {:ok, _} <- Directory.append(record) do
          json(conn, 200, %{"ok" => true, "handle" => handle, "seq" => record["seq"]})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/houses/:handle" do
    viewer = viewer(conn)

    case Directory.latest(handle) do
      {:ok, %{"tombstoned" => true}} ->
        json(conn, 410, %{
          "error" => %{"code" => "retired", "message" => "this handle is retired"}
        })

      {:ok, head} ->
        if visible_record?(handle, head, viewer) do
          owner? = match?(%{handle: ^handle}, viewer)

          json(conn, 200, %{
            "record" => head["record"],
            "fingerprint" => head["fingerprint"],
            "admission" => admission_view(handle, owner?)
          })
        else
          fail(conn, :not_found)
        end

      {:error, _} ->
        fail(conn, :not_found)
    end
  end

  get "/v1/houses/:handle/records" do
    conn = Plug.Conn.fetch_query_params(conn)
    viewer = viewer(conn)
    since = int_param(conn.query_params["since"], 0)

    case Directory.latest(handle) do
      {:ok, %{"tombstoned" => true}} ->
        fail(conn, :retired)

      {:ok, head} ->
        if visible_record?(handle, head, viewer) do
          {:ok, records} = Directory.history(handle, since)
          owner? = match?(%{handle: ^handle}, viewer)

          json(conn, 200, %{
            "handle" => handle,
            "records" => records,
            "admission" => admission_view(handle, owner?)
          })
        else
          fail(conn, :not_found)
        end

      {:error, _} ->
        fail(conn, :not_found)
    end
  end

  # ---- directory feed and mirroring -------------------------------------

  get "/v1/directory" do
    conn = Plug.Conn.fetch_query_params(conn)
    since = int_param(conn.query_params["since"], 0)
    limit = conn.query_params["limit"] |> int_param(@default_limit) |> min(@max_limit) |> max(0)

    {:ok, records} = Directory.feed(since, limit)

    records =
      Enum.filter(records, fn record ->
        (record["visibility"] || "public") == "public" and Admission.admitted?(record["handle"])
      end)

    json(conn, 200, %{"records" => records})
  end

  post "/v1/mirror" do
    case read_json(conn) do
      {:ok, conn, raw, %{"records" => records}} when is_list(records) ->
        with {:ok, _peer} <- Peers.verify(conn, raw) do
          {:ok, results} = Directory.mirror(records)

          json(conn, 200, %{
            "results" =>
              Enum.map(results, fn {handle, result} ->
                %{"handle" => handle, "result" => to_string(result)}
              end)
          })
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:ok, conn, _raw, _body} ->
        fail(conn, :bad_request)

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  # ---- reports ----------------------------------------------------------

  post "/v1/reports" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- admitted_writer(requester.handle),
             {:ok, record} <-
               Admission.report(body["handle"], requester.handle, body["reason"], body["detail"]) do
          json(conn, 202, %{"ok" => true, "id" => record["id"]})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  # ---- rooms ------------------------------------------------------------

  post "/v1/rooms" do
    case read_json(conn) do
      {:ok, conn, raw, record} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- same_handle(requester, record["handle"]),
             :ok <- room_permission(requester.handle, record["room"]) do
          case Rooms.register(record) do
            {:ok, :unchanged} ->
              json(conn, 200, %{"ok" => true, "unchanged" => true})

            {:ok, info} ->
              json(conn, 201, %{
                "ok" => true,
                "handle" => info.handle,
                "room" => info.room,
                "seq" => info.seq
              })

            {:error, reason} ->
              fail(conn, reason)
          end
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/rooms/:handle" do
    case Rooms.list(handle) do
      {:ok, heads} ->
        json(conn, 200, %{"handle" => handle, "rooms" => Enum.map(heads, &room_meta/1)})
    end
  end

  get "/v1/rooms/:handle/:room" do
    viewer = viewer(conn)

    case Rooms.latest(handle, room) do
      {:ok, head} ->
        if Admission.admitted?(handle) or match?(%{handle: ^handle}, viewer) do
          json(conn, 200, room_meta(head))
        else
          fail(conn, :room_closed)
        end

      {:error, _} ->
        fail(conn, :not_found)
    end
  end

  post "/v1/rooms/:handle/:room/token" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             {:ok, grant} <- Rooms.grant(handle, room, requester, body) do
          json(conn, 200, grant)
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  post "/v1/rooms/:handle/:room/revoke" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- Rooms.revoke(handle, room, requester, body["jti"], body["expires"]) do
          json(conn, 200, %{"ok" => true, "jti" => body["jti"]})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  # The control plane decides whether this room is a mesh or an SFU. The grant
  # is verified exactly as the socket verifies it, and the token's subject is
  # the grant's jti, never a handle. No SFU configured still answers 200 mesh
  # so a client can call this always; a threshold-sized room with no usable
  # SFU answers 503 rather than silently building a mesh that cannot carry it.
  post "/v1/rooms/:handle/:room/sfu/token" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             {:ok, grant} <- Rooms.verify_grant(body["grant"]),
             :ok <- grant_room(grant, handle, room),
             :ok <- grant_join(grant),
             :ok <- grant_subject(grant, requester) do
          sfu_token(conn, handle, room, grant)
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  # Owner-only. The grant is revoked at the switch (so its socket closes and it
  # cannot be used again) and the participant is removed from the SFU best
  # effort. The token's own five-minute ceiling is the backstop.
  post "/v1/rooms/:handle/:room/sfu/revoke" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             {:ok, head} <- Rooms.latest(handle, room),
             :ok <- room_owner(head, requester),
             :ok <- Rooms.revoke(handle, room, requester, body["jti"], nil) do
          json(conn, 200, %{
            "ok" => true,
            "jti" => body["jti"],
            "removed" => remove_sfu_participant(head, body["jti"])
          })
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  post "/v1/rooms/:handle/:room/rentals" do
    case read_json(conn) do
      {:ok, conn, raw, record} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- same_handle(requester, handle),
             :ok <- record_handle(record, handle),
             :ok <- rental_room(record, room),
             {:ok, _head} <- Rooms.latest(handle, room),
             {:ok, rental} <- Rentals.create(record) do
          json(conn, 201, rental)
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/rooms/:handle/:room/rentals" do
    case Rooms.latest(handle, room) do
      {:ok, _head} ->
        {:ok, rentals} = Rentals.list(handle, room)
        json(conn, 200, %{"rentals" => rentals})

      {:error, _} ->
        fail(conn, :not_found)
    end
  end

  get "/v1/rooms/:handle/:room/rentals/active" do
    case Rentals.active(handle, room) do
      {:ok, nil} -> fail(conn, :not_open)
      {:ok, rental} -> json(conn, 200, rental)
    end
  end

  post "/v1/rooms/:handle/:room/rentals/:id/cancel" do
    with {:ok, requester} <- Auth.verify(conn, ""),
         :ok <- same_handle(requester, handle),
         {:ok, rental} <- Rentals.cancel(handle, room, id) do
      json(conn, 200, %{"ok" => true, "rental" => rental})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/rooms/:handle/:room/tickets" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             {:ok, ticket} <- Rooms.issue_ticket(handle, room, requester, body) do
          json(conn, 201, ticket)
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/rooms/:handle/:room/tickets" do
    with {:ok, requester} <- Auth.verify(conn, ""),
         :ok <- same_handle(requester, handle),
         {:ok, tickets} <- Rooms.list_tickets(handle, room) do
      json(conn, 200, %{"tickets" => tickets})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/rooms/:handle/:room/passes" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             {:ok, pass} <-
               Rooms.issue_ticket(handle, room, requester, Map.put_new(body, "role", "resident")) do
          json(conn, 201, pass)
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/rooms/:handle/:room/passes" do
    with {:ok, requester} <- Auth.verify(conn, ""),
         :ok <- same_handle(requester, handle),
         {:ok, tickets} <- Rooms.list_tickets(handle, room) do
      passes = Enum.filter(tickets, &(&1["role"] == "resident"))
      json(conn, 200, %{"passes" => passes})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/rooms/:handle/:room/door" do
    case Rooms.latest(handle, room) do
      {:ok, _head} -> json(conn, 200, Rentals.door(handle, room))
      {:error, _} -> fail(conn, :not_found)
    end
  end

  # The room's signaling channel: a WebSocket that relays offers, answers and
  # ICE between the houses joined to one room. The grant's `jti` names the
  # socket; media never touches the switch. A revoked or suspended grant closes
  # the channel on the socket's next check, not on the client's next message.
  get "/v1/rooms/:handle/:room/ws" do
    conn = Plug.Conn.fetch_query_params(conn)
    token = conn.params["grant"]

    with true <- websocket?(conn) || {:error, :not_websocket},
         {:ok, payload} <- Rooms.verify_grant(token),
         :ok <- grant_room(payload, handle, room),
         :ok <- grant_join(payload),
         :ok <- consume_help_agent(payload) do
      WebSockAdapter.upgrade(
        conn,
        Junderground.Signaling.Socket,
        %{
          token: token,
          handle: handle,
          room: room,
          jti: payload["jti"],
          subject: payload["sub"],
          name: payload["name"] || "",
          role: payload["role"] || "guest",
          caps: payload["caps"] || []
        },
        timeout: Application.get_env(:junderground, :ws_idle_timeout, 120_000)
      )
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/rooms/:handle/:room/presence" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             {:ok, payload} <- Rooms.verify_grant(body["grant"]),
             :ok <- grant_room(payload, handle, room),
             :ok <- grant_subject(payload, requester),
             door = Rentals.door(handle, room),
             ticketed = ticketed?(payload),
             {notify_at, evict_at} = presence_times(ticketed, door),
             {:ok, entry, roster} <-
               Presence.join(
                 handle <> "/" <> room,
                 requester.handle,
                 payload["caps"] || [],
                 payload["jti"],
                 body["ttl"],
                 %{"ticketed" => ticketed, "notify_at" => notify_at, "evict_at" => evict_at}
               ) do
          json(conn, 200, %{
            "presence_id" => entry["id"],
            "expires" => entry["expires"],
            "room" => handle <> "/" <> room,
            "roster" => roster,
            "count" => length(roster),
            "door" => door
          })
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  post "/v1/rooms/:handle/:room/presence/leave" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- Presence.leave(handle <> "/" <> room, body["presence_id"], requester.handle) do
          json(conn, 200, %{"ok" => true})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/rooms/:handle/:room/presence" do
    case Rooms.latest(handle, room) do
      {:ok, head} ->
        viewer = viewer(conn)

        open? =
          head["record"]["policy"] == "open" or head["advertised"] or
            match?(%{handle: ^handle}, viewer)

        if open? do
          {:ok, roster} = Presence.roster(handle <> "/" <> room)
          door = Rentals.door(handle, room)

          # At the rental start the non-ticketed are out, even if their entry was
          # created before the rental existed.
          roster =
            if door["state"] == "in_window",
              do: Enum.reject(roster, &(&1["ticketed"] == false)),
              else: roster

          json(conn, 200, %{
            "room" => handle <> "/" <> room,
            "roster" => roster,
            "count" => length(roster),
            "door" => door
          })
        else
          fail(conn, :forbidden)
        end

      {:error, _} ->
        fail(conn, :not_found)
    end
  end

  # ---- administrator (a person or an approval agent) --------------------

  get "/v1/admin/queue" do
    with {:ok, _admin} <- Admin.verify(conn, "") do
      json(conn, 200, Admission.queue())
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/admin/houses/:handle" do
    with {:ok, _admin} <- Admin.verify(conn, ""),
         {:ok, head} <- Directory.latest(handle) do
      {:ok, records} = Directory.history(handle)
      {:ok, admission} = Admission.status(handle)

      json(conn, 200, %{
        "record" => head["record"],
        "fingerprint" => head["fingerprint"],
        "admission" => admission,
        "records" => records
      })
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/admin/houses/:handle/status" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, admin} <- Admin.verify(conn, raw),
             {:ok, record} <-
               Admission.decide(
                 handle,
                 body["status"],
                 "admin:" <> String.slice(admin.admin, 0, 12),
                 body["reason"],
                 body["review_at"]
               ) do
          json(conn, 200, %{"ok" => true, "admission" => record})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/admin/audit" do
    conn = Plug.Conn.fetch_query_params(conn)
    since = int_param(conn.query_params["since"], 0)

    with {:ok, _admin} <- Admin.verify(conn, ""),
         {:ok, records} <- Admission.audit(since) do
      json(conn, 200, %{"decisions" => records})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/admin/reports" do
    conn = Plug.Conn.fetch_query_params(conn)
    since = int_param(conn.query_params["since"], 0)

    with {:ok, _admin} <- Admin.verify(conn, ""),
         {:ok, records} <- Admission.reports(since) do
      json(conn, 200, %{"reports" => records})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/admin/houses/:handle/review" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, admin} <- Admin.verify(conn, raw),
             {:ok, result} <-
               Admission.review(
                 handle,
                 body["verdict"],
                 "admin:" <> String.slice(admin.admin, 0, 12),
                 body["detail"] || "",
                 body["evidence"] || ""
               ) do
          json(conn, 200, result)
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  post "/v1/admin/language" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, _admin} <- Admin.verify(conn, raw),
             {:ok, language} <- Lexicon.set_language(body["language"]) do
          json(conn, 200, %{"language" => language})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/admin/reviews" do
    conn = Plug.Conn.fetch_query_params(conn)
    since = int_param(conn.query_params["since"], 0)

    with {:ok, _admin} <- Admin.verify(conn, ""),
         {:ok, records} <- Admission.reviews(since) do
      json(conn, 200, %{"reviews" => records})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/admin/lexicon" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, _admin} <- Admin.verify(conn, raw),
             :ok <- lexicon_body(body),
             {:ok, added} <- Lexicon.learn(body["kind"], body["canonical"], body["aliases"] || []) do
          json(conn, 200, %{"ok" => true, "added" => added})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/admin/peers" do
    with {:ok, _admin} <- Admin.verify(conn, "") do
      {:ok, peers} = Peers.list()
      json(conn, 200, %{"peers" => peers, "queue" => Peers.queue()})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/admin/peers/queue" do
    with {:ok, _admin} <- Admin.verify(conn, "") do
      json(conn, 200, Peers.queue())
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/admin/peers/audit" do
    conn = Plug.Conn.fetch_query_params(conn)
    since = int_param(conn.query_params["since"], 0)

    with {:ok, _admin} <- Admin.verify(conn, ""),
         {:ok, records} <- Peers.audit(since) do
      json(conn, 200, %{"decisions" => records})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/admin/peers/:id/status" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, admin} <- Admin.verify(conn, raw),
             {:ok, peer} <-
               Peers.decide(
                 id,
                 body["status"],
                 "admin:" <> String.slice(admin.admin, 0, 12),
                 body["reason"],
                 body["review_at"]
               ) do
          json(conn, 200, %{"ok" => true, "id" => peer["id"], "status" => peer["status"]})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  # ---- applications ------------------------------------------------------
  # The public ingress for a person who has no house handle. The house collects
  # over its signed rail; the applicant keeps a private token for the answer.

  post "/v1/apply/:handle" do
    case read_json(conn) do
      {:ok, conn, _raw, body} ->
        ip = conn.remote_ip |> :inet.ntoa() |> to_string()

        case Applications.create(handle, body, ip) do
          {:ok, app} -> json(conn, 202, Map.put(app, "ok", true))
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/apply/:id" do
    conn = Plug.Conn.fetch_query_params(conn)
    token = conn.params["token"]

    case Applications.status(id, token) do
      {:ok, app} -> json(conn, 200, app)
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/houses/:handle/applications" do
    conn = Plug.Conn.fetch_query_params(conn)
    since = int_param(conn.params["since"], 0)

    with {:ok, requester} <- Auth.verify(conn, ""),
         :ok <- same_handle(requester, handle),
         {:ok, apps} <- Applications.list(handle, since) do
      json(conn, 200, %{"applications" => apps})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/houses/:handle/applications/:id/status" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- same_handle(requester, handle),
             {:ok, app} <- Applications.decide(handle, id, body["status"]) do
          json(conn, 200, %{"ok" => true, "application" => app})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  # ---- remote access codes ----------------------------------------------
  # The house registers a code beside a one-use pass. A person with no JawnOS
  # spends the code on the public page and gets a download URL; the downloaded
  # agent fetches the room and pass with its own token from the same address,
  # and the house collects and confirms the waiting session over its signed rail.

  post "/v1/houses/:handle/remote/codes" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- same_handle(requester, handle),
             :ok <- Remote.register(handle, body) do
          json(conn, 201, %{"ok" => true})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  post "/v1/remote/redeem" do
    case read_json(conn) do
      {:ok, conn, _raw, body} ->
        ip = conn.remote_ip |> :inet.ntoa() |> to_string()

        case Remote.redeem(body["code"], ip) do
          {:ok, reply} -> json(conn, 200, Map.put(reply, "ok", true))
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  get "/v1/remote/session" do
    conn = Plug.Conn.fetch_query_params(conn)
    token = conn.params["t"] || conn.params["token"]
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    case Remote.session(token, ip) do
      {:ok, reply} -> json(conn, 200, Map.put(reply, "ok", true))
      {:error, reason} -> fail(conn, reason)
    end
  end

  get "/v1/houses/:handle/remote/requests" do
    with {:ok, requester} <- Auth.verify(conn, ""),
         :ok <- same_handle(requester, handle),
         {:ok, requests} <- Remote.pending(handle) do
      json(conn, 200, %{"requests" => requests})
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/houses/:handle/remote/requests/:code/confirm" do
    case read_json(conn) do
      {:ok, conn, raw, _body} ->
        with {:ok, requester} <- Auth.verify(conn, raw),
             :ok <- same_handle(requester, handle),
             :ok <- Remote.confirm(handle, code) do
          json(conn, 200, %{"ok" => true})
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  # ---- customer-initiated remote help ----------------------------------
  # An anonymous installed agent mints a code and a switch-owned waiting room.
  # The customer reads the code to an operator, whose approved House redeems it
  # over its signed rail and joins as the viewer. The switch relays signaling
  # only: it creates no viewer at mint and never stores media or a house key.

  post "/v1/remote/help" do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    case Help.mint(ip) do
      {:ok, reply} -> json(conn, 200, Map.put(reply, "ok", true))
      {:error, reason} -> fail(conn, reason)
    end
  end

  post "/v1/remote/help/redeem" do
    case read_json(conn) do
      {:ok, conn, raw, body} ->
        with {:ok, requester} <- Auth.verify(conn, raw) do
          ip = conn.remote_ip |> :inet.ntoa() |> to_string()

          case Help.redeem(body["code"], requester.handle, ip) do
            {:ok, reply} -> json(conn, 200, Map.put(reply, "ok", true))
            {:error, reason} -> fail(conn, reason)
          end
        else
          {:error, reason} -> fail(conn, reason)
        end

      {:error, conn, reason} ->
        fail(conn, reason)
    end
  end

  match _ do
    fail(conn, :not_found)
  end

  # ---- helpers ----------------------------------------------------------

  # Caddy is the only public door: it owns the interface, the switch listens on
  # loopback, and Caddy's reverse_proxy appends the address it actually saw to
  # X-Forwarded-For. Trust that header only when the immediate peer is loopback
  # (our own proxy). From any other peer the header is caller-supplied, so it is
  # ignored. Take the rightmost entry: it is the hop Caddy added, while anything
  # to its left is whatever the client chose to send. An absent or unparseable
  # value leaves remote_ip unchanged, so the redeem budget and the same-address
  # session check still key on a real address.
  defp forwarded_ip(%Plug.Conn{remote_ip: peer} = conn, _opts) do
    if loopback?(peer) do
      case forwarded_client(conn) do
        {:ok, ip} -> %{conn | remote_ip: ip}
        :error -> conn
      end
    else
      conn
    end
  end

  defp client_ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_peer), do: false

  defp forwarded_client(conn) do
    conn
    |> Plug.Conn.get_req_header("x-forwarded-for")
    |> Enum.join(",")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last()
    |> parse_forwarded_ip()
  end

  defp parse_forwarded_ip(nil), do: :error

  defp parse_forwarded_ip(value) do
    case :inet.parse_address(String.to_charlist(unbracket(value))) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  # Some proxies write an IPv6 literal with a port as `[2001:db8::1]:443`.
  defp unbracket("[" <> rest) do
    [host | _] = String.split(rest, "]", parts: 2)
    host
  end

  defp unbracket(value), do: value

  defp sfu_token(conn, handle, room, grant) do
    with {:ok, head} <- Rooms.latest(handle, room) do
      record = head["record"]
      max = record["max"] || 16
      peers = Sfu.peer_count(handle <> "/" <> room)
      now = System.system_time(:second)

      cond do
        is_integer(max) and peers >= max ->
          fail(conn, :room_full)

        Sfu.mode(record, peers) == "sfu" ->
          if Sfu.available?() do
            case Junderground.Sfu.Token.mint(grant) do
              {:ok, minted} ->
                remember_sfu_grant(grant, minted)

                json(conn, 200, %{
                  "mode" => "sfu",
                  "url" => Sfu.url(),
                  "room" => minted.room,
                  "token" => minted.token,
                  "expires" => minted.expires,
                  "ice_servers" => Turn.credentials(grant["sub"], max(minted.expires - now, 0)),
                  "peers" => peers
                })

              {:error, reason} ->
                fail(conn, reason)
            end
          else
            conn
            |> Plug.Conn.put_resp_header("retry-after", "30")
            |> json(503, %{"error" => %{"code" => "sfu_unavailable"}})
          end

        true ->
          json(conn, 200, %{
            "mode" => "mesh",
            "room" => handle <> "/" <> room,
            "peers" => peers,
            "ice_servers" => Turn.credentials(grant["sub"], max((grant["exp"] || now) - now, 0)),
            "media" => Sfu.media(record, peers)
          })
      end
    else
      {:error, reason} -> fail(conn, reason)
    end
  end

  defp remember_sfu_grant(grant, minted) do
    entry =
      Map.take(grant, [
        "jti",
        "room",
        "room_key",
        "exp",
        "epoch",
        "role",
        "caps",
        "sub",
        "ticketed",
        "rental",
        "kind"
      ])
      |> Map.put("opaque", minted.room)

    if Process.whereis(Junderground.Sfu.Local) do
      Junderground.Sfu.Local.remember(entry)
    else
      # The bookkeeping process is started by the application; a switch running
      # without it still mints tokens, but the reconciler cannot see them.
      :ok
    end
  end

  defp room_owner(%{"record" => %{"handle" => handle}}, %{handle: handle}), do: :ok
  defp room_owner(_head, _requester), do: {:error, :forbidden}

  defp remove_sfu_participant(head, jti) when is_binary(jti) do
    if Sfu.enabled?() do
      Sfu.Client.remove_participant(Sfu.opaque_room(head["room_key"]), jti) == :ok
    else
      false
    end
  rescue
    _ -> false
  end

  defp remove_sfu_participant(_head, _jti), do: false

  defp viewer(conn) do
    case Auth.verify(conn, "") do
      {:ok, requester} -> requester
      _ -> nil
    end
  end

  defp visible_record?(handle, head, viewer) do
    cond do
      not Admission.admitted?(handle) ->
        match?(%{handle: ^handle}, viewer)

      (head["record"]["visibility"] || "public") == "public" ->
        true

      true ->
        match?(%{handle: ^handle}, viewer)
    end
  end

  defp admission_view(handle, owner?) do
    case Admission.status(handle) do
      {:ok, record} ->
        base = %{
          "status" => record["status"],
          "since" => record["since"],
          "review_at" => record["review_at"]
        }

        if owner?, do: Map.put(base, "reason", record["reason"]), else: base

      _ ->
        %{"status" => "unregistered"}
    end
  end

  defp room_meta(head) do
    record = head["record"]

    %{
      "handle" => record["handle"],
      "room" => record["room"],
      "name" => record["name"],
      "constructs" => head["constructs"],
      "scope" => head["scope"],
      "advertised" => head["advertised"],
      "policy" => record["policy"],
      "max" => record["max"],
      "recording" => record["recording"],
      "expires" => record["expires"],
      "room_key" => head["room_key"]
    }
  end

  defp room_permission(handle, room) do
    case Rooms.latest(handle, room) do
      {:ok, _head} ->
        if Admission.may_write?(handle), do: :ok, else: {:error, :not_admitted}

      _ ->
        if Admission.may_create_room?(handle), do: :ok, else: {:error, :not_admitted}
    end
  end

  defp admitted_writer(handle) do
    if Admission.may_write?(handle), do: :ok, else: {:error, :not_admitted}
  end

  defp peer_count do
    if Process.whereis(Peers) do
      case Peers.list() do
        {:ok, peers} -> length(peers)
        _ -> 0
      end
    else
      0
    end
  end

  defp rental_room(%{"room" => value}, room) do
    if value == room, do: :ok, else: {:error, :wrong_room}
  end

  defp rental_room(_record, _room), do: {:error, :bad_room}

  defp presence_times(true, _door), do: {0, 0}
  defp presence_times(false, door), do: {door["notify_at"] || 0, door["starts_at"] || 0}

  defp lexicon_body(body) do
    cond do
      body["kind"] not in Constructs.names() ->
        {:error, :bad_lexicon}

      not is_binary(body["canonical"]) or byte_size(body["canonical"]) > 120 ->
        {:error, :bad_lexicon}

      not is_list(body["aliases"]) or length(body["aliases"]) > 40 ->
        {:error, :bad_lexicon}

      not Enum.all?(body["aliases"], &(is_binary(&1) and byte_size(&1) <= 120)) ->
        {:error, :bad_lexicon}

      true ->
        :ok
    end
  end

  defp ticketed?(payload) do
    payload["ticketed"] == "yes" or payload["kind"] == "ticket" or
      is_binary(payload["rental"]) or payload["role"] in ["citizen", "resident"]
  end

  defp websocket?(conn) do
    conn
    |> Plug.Conn.get_req_header("upgrade")
    |> Enum.any?(&(String.downcase(&1) == "websocket"))
  end

  defp grant_join(payload) do
    if "join" in (payload["caps"] || []), do: :ok, else: {:error, :forbidden}
  end

  # A help agent grant is spent by its first join. A viewer grant is not.
  defp consume_help_agent(%{"kind" => "help_agent", "room" => room, "jti" => jti}) do
    Help.consume_agent(room, jti)
  end

  defp consume_help_agent(_payload), do: :ok

  defp grant_room(%{"room" => value}, handle, room) do
    if value == handle <> "/" <> room, do: :ok, else: {:error, :wrong_room}
  end

  defp grant_room(_payload, _handle, _room), do: {:error, :bad_grant}

  defp grant_subject(%{"sub" => sub}, %{handle: handle}) do
    if sub == handle, do: :ok, else: {:error, :forbidden}
  end

  defp grant_subject(_payload, _requester), do: {:error, :bad_grant}

  defp same_handle(%{handle: handle}, handle), do: :ok
  defp same_handle(_requester, _handle), do: {:error, :forbidden}

  defp record_handle(record, handle) do
    if is_map(record) and record["handle"] == handle, do: :ok, else: {:error, :bad_handle}
  end

  defp int_param(value, _default) when is_integer(value), do: value

  defp int_param(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp int_param(_value, default), do: default

  defp read_json(conn) do
    case Plug.Conn.read_body(conn, length: @max_body) do
      {:ok, body, conn} ->
        case JSON.decode(body) do
          {:ok, map} when is_map(map) -> {:ok, conn, body, map}
          _ -> {:error, conn, :bad_json}
        end

      {:more, _partial, conn} ->
        {:error, conn, :too_large}

      {:error, _reason} ->
        {:error, conn, :read_failed}
    end
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, JSON.encode!(body))
  end

  defp fail(conn, reason) when is_atom(reason) do
    json(conn, status_for(reason), %{"error" => %{"code" => to_string(reason)}})
  end

  defp status_for(:not_found), do: 404
  defp status_for(:room_full), do: 409
  defp status_for(:unknown_house), do: 404
  defp status_for(:missing_auth), do: 401
  defp status_for(:stale_timestamp), do: 401
  defp status_for(:bad_timestamp), do: 401
  defp status_for(:bad_signature), do: 401
  defp status_for(:forbidden), do: 403
  defp status_for(:not_admin), do: 403
  defp status_for(:not_admitted), do: 403
  defp status_for(:invite_required), do: 403
  defp status_for(:retired), do: 410
  defp status_for(:expired), do: 410
  defp status_for(:room_closed), do: 410
  defp status_for(:ticket_required), do: 403
  defp status_for(:ticket_spent), do: 409
  defp status_for(:ticket_not_found), do: 404
  defp status_for(:wrong_room), do: 403
  defp status_for(:bad_grant), do: 422
  defp status_for(:not_open), do: 409
  defp status_for(:door_closed), do: 403
  defp status_for(:overlap), do: 409
  defp status_for(:outside_rental), do: 409
  defp status_for(:bad_window), do: 422
  defp status_for(:window_too_long), do: 422
  defp status_for(:bad_label), do: 422
  defp status_for(:bad_event), do: 422
  defp status_for(:bad_sku), do: 422
  defp status_for(:bad_capacity), do: 422
  defp status_for(:bad_bind), do: 422
  defp status_for(:bad_meta), do: 422
  defp status_for(:bad_uses), do: 422
  defp status_for(:bad_expires), do: 422
  defp status_for(:bad_scope), do: 422
  defp status_for(:bad_guest_window), do: 422
  defp status_for(:bad_citizen), do: 422
  defp status_for(:bad_fee), do: 422
  defp status_for(:bad_guest_price), do: 422
  defp status_for(:bad_currency), do: 422
  defp status_for(:bad_role), do: 422
  defp status_for(:bad_grants), do: 422
  defp status_for(:bad_warranty), do: 422
  defp status_for(:bad_lexicon), do: 422
  defp status_for(:bad_language), do: 422

  defp status_for(reason)
       when reason in [
              :replay,
              :taken,
              :stale,
              :gap,
              :broken_chain,
              :wrong_key,
              :not_registered,
              :bad_first_seq
            ],
       do: 409

  defp status_for(:rate_limited), do: 429
  defp status_for(:queue_full), do: 503
  defp status_for(:nonce_store_full), do: 503
  defp status_for(:revoked), do: 409
  defp status_for(:not_websocket), do: 426
  defp status_for(_), do: 422
end
