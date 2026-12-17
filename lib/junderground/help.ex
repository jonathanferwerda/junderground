defmodule Junderground.Help do
  @moduledoc """
  Customer-initiated remote help.

  This is the reverse of `Junderground.Remote`: an installed agent with no
  JawnOS mints a one-use code and a switch-owned waiting room, the customer
  reads the code to an operator, and the operator's approved House redeems it
  with its signed rail to become the viewer. The switch only relays signaling;
  it never sees a screen, input or a House private key.

  A mint stores the code, its room, the agent grant's `jti` and the expiries.
  The agent grant is one use: the first WebSocket join spends it, and the room
  is destroyed with the code. The House name comes from its directory record
  and is carried in the viewer's grant, never a key.
  """

  use GenServer

  require Logger

  alias Junderground.{Admission, Directory, Keys, Rooms, ServerKey}

  @table :junderground_help
  @code_re ~r/\A[A-Z0-9]{8}\z/
  @alphabet ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
  @code_ttl 300
  @session_ttl 600
  @mint_per_ip 10
  @redeem_per_ip 20
  @window 600
  @max_rooms 200
  # A house handle cannot contain `@`, so this subject can never collide with
  # an admission entry (and so can never be suspended by one).
  @agent_sub "agent@help"
  @agent_caps ["join", "publish_audio", "publish_video", "subscribe"]
  @viewer_caps ["join", "subscribe"]
  @max_name 200

  # ---- api -----------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Mint a code, a switch-owned waiting room and a one-use agent grant."
  def mint(ip), do: GenServer.call(__MODULE__, {:mint, ip})

  @doc "Spend a code for an approved House and mint its viewer grant."
  def redeem(code, house, ip), do: GenServer.call(__MODULE__, {:redeem, code, house, ip})

  @doc "Spend the agent grant once, on its first WebSocket join."
  def consume_agent(room, jti), do: GenServer.call(__MODULE__, {:consume_agent, room, jti})

  # ---- server --------------------------------------------------------------

  @impl true
  def init(opts) do
    dir = Keyword.get(opts, :data_dir, Application.get_env(:junderground, :data_dir, "data"))
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "help.dets")
    :dets.close(@table)

    {:ok, _} =
      :dets.open_file(@table,
        file: String.to_charlist(path),
        type: :set,
        auto_save: 2_000
      )

    File.chmod!(path, 0o600)

    handle = Keyword.get(opts, :handle, Application.get_env(:junderground, :help_handle, "help"))

    house =
      case ensure_house(handle) do
        :ok ->
          :ok

        {:error, reason} = error ->
          Logger.warning("help house #{handle} is unavailable: #{inspect(reason)}")
          error
      end

    {:ok, %{rates: %{}, handle: handle, house: house}}
  end

  @impl true
  def terminate(_reason, _state) do
    :dets.close(@table)
    :ok
  end

  @impl true
  def handle_call({:mint, ip}, _from, state) do
    now = System.system_time(:second)
    state = prune(state, now)

    cond do
      state.house != :ok ->
        {:reply, {:error, :not_admitted}, state}

      rate_limited(state, :mint, ip, now, @mint_per_ip) ->
        {:reply, {:error, :rate_limited}, state}

      waiting_rooms() >= @max_rooms ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        state = bump(state, :mint, ip, now)
        code = unique_code()
        room = "help-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
        code_expires = now + code_ttl()
        session_expires = now + session_ttl()

        with {:ok, _info} <- create_room(state.handle, room, session_expires),
             {:ok, agent} <-
               Rooms.help_grant(state.handle, room, %{
                 "sub" => @agent_sub,
                 "caps" => @agent_caps,
                 "kind" => "help_agent",
                 "ttl" => session_expires
               }) do
          record = %{
            "code" => code,
            "room" => room,
            "handle" => state.handle,
            "expires" => code_expires,
            "session_expires" => session_expires,
            "agent_jti" => agent["jti"],
            "agent_used" => false,
            "redeemed" => nil
          }

          :dets.insert(@table, {{:code, code}, record})

          {:reply,
           {:ok,
            %{
              "code" => code,
              "room" => state.handle <> "/" <> room,
              "agent_ws" => ws_url(state.handle, room, agent["grant"]),
              "agent_pass" => agent["grant"],
              "expires" => session_expires,
              "handle" => state.handle
            }}, state}
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:redeem, code, house, ip}, _from, state) do
    now = System.system_time(:second)
    state = prune(state, now)
    code = normalize(code)

    cond do
      not Regex.match?(@code_re, code) ->
        {:reply, {:error, :not_found}, state}

      rate_limited(state, :redeem, ip, now, @redeem_per_ip) ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        state = bump(state, :redeem, ip, now)
        redeem_code(code, house, now, state)
    end
  end

  def handle_call({:consume_agent, room, jti}, _from, state) do
    now = System.system_time(:second)
    state = prune(state, now)
    room = strip_handle(room, state.handle)

    case lookup_room(room) do
      nil ->
        {:reply, {:error, :not_found}, state}

      rec ->
        cond do
          rec["agent_jti"] != jti ->
            {:reply, {:error, :not_found}, state}

          rec["agent_used"] ->
            {:reply, {:error, :not_found}, state}

          rec["session_expires"] <= now ->
            {:reply, {:error, :expired}, state}

          true ->
            :dets.insert(@table, {{:code, rec["code"]}, Map.put(rec, "agent_used", true)})
            {:reply, :ok, state}
        end
    end
  end

  # ---- redemption ----------------------------------------------------------

  defp redeem_code(code, house, now, state) do
    # The signed rail already proved the key is live. A code is only spent for
    # a House an administrator has approved; a pending one leaves it intact.
    with {:ok, %{"status" => "approved"}} <- Admission.status(house),
         {:ok, head} <- Directory.live(house),
         {:ok, rec} <- fetch_code(code),
         :ok <- code_live(rec, now),
         {:ok, viewer} <-
           Rooms.help_grant(state.handle, rec["room"], %{
             "sub" => house,
             "name" => house_name(head, house),
             "caps" => @viewer_caps,
             "kind" => "help_viewer",
             "ttl" => min(now + grant_ttl(), rec["session_expires"])
           }) do
      :dets.insert(@table, {{:code, code}, Map.put(rec, "redeemed", now)})

      {:reply,
       {:ok,
        %{
          "handle" => house,
          "name" => house_name(head, house),
          "room" => state.handle <> "/" <> rec["room"],
          "viewer_ws" => ws_url(state.handle, rec["room"], viewer["grant"]),
          "grant" => viewer["grant"],
          "expires" => viewer["expires"]
        }}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :not_admitted}, state}
    end
  end

  defp fetch_code(code) do
    case :dets.lookup(@table, {:code, code}) do
      [{{:code, ^code}, rec}] -> {:ok, rec}
      _ -> {:error, :not_found}
    end
  end

  defp code_live(rec, now) do
    cond do
      rec["session_expires"] <= now -> {:error, :expired}
      rec["expires"] <= now -> {:error, :expired}
      rec["redeemed"] != nil -> {:error, :not_found}
      true -> :ok
    end
  end

  defp house_name(head, house) do
    case head["record"]["name"] do
      name when is_binary(name) and name != "" -> String.slice(name, 0, @max_name)
      _ -> house
    end
  end

  # ---- help house ----------------------------------------------------------

  # The waiting room belongs to the switch, not to a House. The switch's own
  # key signs one unlisted directory entry, approved in Admission so its rooms
  # pass the same ownership check every other room does. A handle already
  # owned by another key is never claimed.
  defp ensure_house(handle) do
    case Directory.live(handle) do
      {:ok, head} ->
        if head["pubkey"] == ServerKey.public_b64(), do: approve(handle), else: {:error, :taken}

      {:error, :not_found} ->
        record =
          Junderground.Record.build("register", handle, ServerKey.public_b64(), 1, %{
            "name" => "Junderground help",
            "visibility" => "unlisted"
          })
          |> Keys.sign_record(ServerKey.private())

        case Directory.register(record) do
          {:ok, _} -> approve(handle)
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Approve the switch's own entry on first boot, but never overturn an
  # administrator's later suspension of it.
  defp approve(handle) do
    case Admission.status(handle) do
      {:ok, %{"status" => "approved"}} ->
        :ok

      {:ok, %{"status" => "pending"}} ->
        decide_approved(handle)

      {:ok, %{"status" => status}}
      when status in ["probation", "rejected", "suspended", "banned"] ->
        {:error, :not_admitted}

      {:error, :not_found} ->
        decide_approved(handle)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decide_approved(handle) do
    case Admission.decide(handle, "approved", "system", "switch-owned help room", 0) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_room(handle, room, expires) do
    Rooms.build(handle, room, ServerKey.public_b64(), 1, %{
      "name" => "Remote help",
      "policy" => "invite",
      "advertised" => "no",
      "max" => 2,
      "expires" => expires
    })
    |> Keys.sign_record(ServerKey.private())
    |> Rooms.register()
  end

  # ---- validation and storage ---------------------------------------------

  defp unique_code do
    code = for _ <- 1..8, into: "", do: <<random_char()>>

    case :dets.lookup(@table, {:code, code}) do
      [] -> code
      _ -> unique_code()
    end
  end

  # Rejection sampling keeps every letter and digit equally likely.
  defp random_char do
    case :crypto.strong_rand_bytes(1) do
      <<n>> when n < 252 -> Enum.at(@alphabet, rem(n, 36))
      _ -> random_char()
    end
  end

  defp normalize(code) when is_binary(code) do
    code
    |> String.upcase()
    |> String.replace(~r/[^A-Z0-9]/, "")
  end

  defp normalize(_), do: ""

  # A grant names the full room (`handle/slug`) and the router passes it here;
  # the record stores only the slug. Accept either form so the agent's first
  # join finds the help record.
  defp strip_handle(room, handle) when is_binary(room) and is_binary(handle) do
    case String.split(room, "/", parts: 2) do
      [^handle, slug] -> slug
      _ -> room
    end
  end

  defp strip_handle(room, _handle), do: room

  defp lookup_room(room) when is_binary(room) do
    :dets.foldl(
      fn
        {{:code, _code}, rec}, nil ->
          if rec["room"] == room, do: rec, else: nil

        _, acc ->
          acc
      end,
      nil,
      @table
    )
  end

  defp lookup_room(_), do: nil

  defp waiting_rooms do
    :dets.foldl(
      fn
        {{:code, _code}, _rec}, acc -> acc + 1
        _, acc -> acc
      end,
      0,
      @table
    )
  end

  defp prune(state, now) do
    expired =
      :dets.foldl(
        fn
          {key, rec}, acc ->
            if is_map(rec) and is_integer(rec["session_expires"]) and
                 rec["session_expires"] <= now,
               do: [key | acc],
               else: acc

          _, acc ->
            acc
        end,
        [],
        @table
      )

    Enum.each(expired, &:dets.delete(@table, &1))

    rates =
      state.rates
      |> Enum.map(fn {key, hits} -> {key, Enum.filter(hits, &(&1 > now - @window))} end)
      |> Enum.reject(fn {_key, hits} -> hits == [] end)
      |> Map.new()

    %{state | rates: rates}
  end

  defp rate_limited(state, kind, ip, now, max) do
    hits = Map.get(state.rates, {kind, hash_ip(ip)}, [])
    Enum.count(hits, &(&1 > now - @window)) >= max
  end

  defp bump(state, kind, ip, now) do
    rates = Map.update(state.rates, {kind, hash_ip(ip)}, [now], &[now | &1])
    %{state | rates: rates}
  end

  defp hash_ip(ip) when is_binary(ip) do
    :crypto.hash(:sha256, ip)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  defp hash_ip(_), do: ""

  defp code_ttl, do: positive_env(:help_code_ttl, @code_ttl)
  defp session_ttl, do: positive_env(:help_session_ttl, @session_ttl)
  defp grant_ttl, do: positive_env(:help_grant_ttl, @session_ttl)

  defp positive_env(key, default) do
    case Application.get_env(:junderground, key, default) do
      value when is_integer(value) and value > 0 -> value
      _ -> default
    end
  end

  defp ws_url(handle, room, grant) do
    base =
      Application.get_env(:junderground, :public_url, "http://localhost:4100")
      |> String.replace_prefix("https://", "wss://")
      |> String.replace_prefix("http://", "ws://")
      |> String.trim_trailing("/")

    base <>
      "/v1/rooms/" <>
      URI.encode(handle) <> "/" <> URI.encode(room) <> "/ws?grant=" <> URI.encode_www_form(grant)
  end
end
