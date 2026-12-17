defmodule Junderground.Remote do
  @moduledoc """
  Short-lived remote-access codes relayed by the switch.

  A house mints a code beside a one-use room pass and registers both here over
  its signed rail. A person with no JawnOS types the code on the public page; the
  switch checks it, spends it, and answers with a one-time download URL. The
  browser never receives the room or the pass: the downloaded agent fetches
  those with its own token, from the same address that spent the code. The house
  collects the waiting sessions over its signed rail and confirms the ones it
  will admit, so the house itself never listens publicly.

  The switch is the ingress, not the viewer: it never stores a picture and never
  holds a house key. A code is one use, a token is short-lived, and the pass is
  revoked by the house as soon as the agent's hello arrives.
  """

  use GenServer

  @table :junderground_remote
  @code_re ~r/\A[A-Z0-9]{8}\z/
  @max_codes_per_house 50
  @max_per_ip 30
  @window 600
  @max_label 200
  @max_room 160
  @max_pass 4096
  @max_life 8 * 3600

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def register(handle, body) when is_binary(handle),
    do: GenServer.call(__MODULE__, {:register, handle, body})

  def redeem(code, ip), do: GenServer.call(__MODULE__, {:redeem, normalize(code), ip})
  def session(token, ip), do: GenServer.call(__MODULE__, {:session, token, ip})
  def pending(handle) when is_binary(handle), do: GenServer.call(__MODULE__, {:pending, handle})
  def confirm(handle, code), do: GenServer.call(__MODULE__, {:confirm, handle, normalize(code)})

  @impl true
  def init(opts) do
    dir = Keyword.get(opts, :data_dir, Application.get_env(:junderground, :data_dir, "data"))
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "remote.dets")
    :dets.close(@table)

    {:ok, _} =
      :dets.open_file(@table,
        file: String.to_charlist(path),
        type: :set,
        auto_save: 2_000
      )

    File.chmod!(path, 0o600)

    {:ok, %{rates: %{}}}
  end

  @impl true
  def handle_call({:register, handle, body}, _from, state) when is_map(body) do
    now = System.system_time(:second)
    state = prune(state, now)

    with :ok <- valid_handle(handle),
         {:ok, code} <- code_field(body["code"]),
         {:ok, room} <- text(body["room"], @max_room, true),
         {:ok, pass} <- text(body["pass"], @max_pass, true),
         {:ok, label} <- text(body["label"], @max_label, false),
         {:ok, expires} <- expiry(body["expires"], now),
         :ok <- room_free(code, handle),
         :ok <- house_has_room(handle) do
      :dets.insert(
        @table,
        {{:code, code},
         %{
           "code" => code,
           "handle" => handle,
           "room" => room,
           "pass" => pass,
           "label" => label,
           "expires" => expires,
           "created" => now,
           "redeemed" => nil,
           "token" => nil,
           "confirmed" => false
         }}
      )

      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:register, _handle, _body}, _from, state),
    do: {:reply, {:error, :bad_field}, state}

  def handle_call({:redeem, code, ip}, _from, state) do
    now = System.system_time(:second)
    state = prune(state, now)

    cond do
      not is_binary(code) or not Regex.match?(@code_re, code) ->
        {:reply, {:error, :bad_code}, state}

      rate_limited(state, ip, now) ->
        {:reply, {:error, :rate_limited}, state}

      true ->
        state = bump(state, ip, now)

        case lookup_code(code) do
          {:ok, rec} ->
            cond do
              rec["expires"] <= now ->
                {:reply, {:error, :expired}, state}

              rec["redeemed"] != nil ->
                {:reply, {:error, :not_found}, state}

              true ->
                token = random_token()

                rec =
                  rec
                  |> Map.put("redeemed", now)
                  |> Map.put("token", token)

                :dets.insert(@table, {{:code, code}, rec})

                :dets.insert(
                  @table,
                  {{:token, token},
                   %{
                     "token" => token,
                     "handle" => rec["handle"],
                     "room" => rec["room"],
                     "pass" => rec["pass"],
                     "expires" => rec["expires"],
                     "ip_hash" => hash_ip(ip),
                     "fetched" => 0
                   }}
                )

                {:reply, {:ok, %{"download" => download_url(token), "expires" => rec["expires"]}},
                 state}
            end

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:session, token, ip}, _from, state) do
    now = System.system_time(:second)
    state = prune(state, now)

    case :dets.lookup(@table, {:token, token}) do
      [{{:token, ^token}, rec}] ->
        cond do
          rec["expires"] <= now ->
            {:reply, {:error, :expired}, state}

          rec["ip_hash"] != hash_ip(ip) ->
            {:reply, {:error, :forbidden}, state}

          true ->
            :dets.insert(@table, {{:token, token}, Map.update(rec, "fetched", 1, &(&1 + 1))})

            {:reply,
             {:ok,
              %{
                "handle" => rec["handle"],
                "room" => rec["room"],
                "pass" => rec["pass"],
                "expires" => rec["expires"]
              }}, state}
        end

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:pending, handle}, _from, state) do
    now = System.system_time(:second)
    state = prune(state, now)

    requests =
      :dets.foldl(
        fn
          {{:code, code}, rec}, acc ->
            if rec["handle"] == handle and rec["redeemed"] != nil and
                 rec["confirmed"] != true and rec["expires"] > now do
              [
                %{
                  "code" => code,
                  "room" => rec["room"],
                  "label" => rec["label"],
                  "redeemed" => rec["redeemed"],
                  "expires" => rec["expires"]
                }
                | acc
              ]
            else
              acc
            end

          _, acc ->
            acc
        end,
        [],
        @table
      )
      |> Enum.sort_by(& &1["redeemed"], :desc)

    {:reply, {:ok, requests}, state}
  end

  def handle_call({:confirm, handle, code}, _from, state) do
    now = System.system_time(:second)
    state = prune(state, now)

    case lookup_code(code) do
      {:ok, rec} ->
        if rec["handle"] == handle do
          :dets.insert(@table, {{:code, code}, Map.put(rec, "confirmed", true)})
          {:reply, :ok, state}
        else
          {:reply, {:error, :forbidden}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # ---- validation ---------------------------------------------------------

  defp normalize(code) when is_binary(code) do
    code
    |> String.upcase()
    |> String.replace(~r/[^A-Z0-9]/, "")
  end

  defp normalize(_), do: ""

  defp valid_handle(handle)
       when is_binary(handle) and byte_size(handle) > 0 and byte_size(handle) <= 64,
       do: :ok

  defp valid_handle(_), do: {:error, :bad_handle}

  defp code_field(nil), do: {:error, :bad_code}

  defp code_field(code) when is_binary(code) do
    code = normalize(code)
    if Regex.match?(@code_re, code), do: {:ok, code}, else: {:error, :bad_code}
  end

  defp code_field(_), do: {:error, :bad_code}

  defp text(nil, _max, true), do: {:error, :bad_field}
  defp text(nil, _max, false), do: {:ok, ""}

  defp text(value, max, required) when is_binary(value) do
    clean = value |> String.slice(0, max + 1) |> String.trim()

    cond do
      byte_size(clean) > max -> {:error, :bad_field}
      required and clean == "" -> {:error, :bad_field}
      true -> {:ok, clean}
    end
  end

  defp text(_, _max, _required), do: {:error, :bad_field}

  defp expiry(value, now) when is_integer(value) and value > now and value <= now + @max_life,
    do: {:ok, value}

  defp expiry(value, _now) when is_integer(value), do: {:error, :bad_expires}
  defp expiry(_, _now), do: {:error, :bad_expires}

  defp room_free(code, handle) do
    case lookup_code(code) do
      {:ok, rec} -> if rec["handle"] == handle, do: :ok, else: {:error, :bad_code}
      {:error, _} -> :ok
    end
  end

  defp house_has_room(handle) do
    count =
      :dets.foldl(
        fn
          {{:code, _code}, rec}, acc ->
            if rec["handle"] == handle and rec["confirmed"] != true, do: acc + 1, else: acc

          _, acc ->
            acc
        end,
        0,
        @table
      )

    if count < @max_codes_per_house, do: :ok, else: {:error, :rate_limited}
  end

  # ---- storage ------------------------------------------------------------

  defp lookup_code(code) do
    case :dets.lookup(@table, {:code, code}) do
      [{{:code, ^code}, rec}] -> {:ok, rec}
      _ -> {:error, :not_found}
    end
  end

  defp prune(state, now) do
    expired =
      :dets.foldl(
        fn
          {key, rec}, acc ->
            if is_map(rec) and is_integer(rec["expires"]) and rec["expires"] <= now,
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
      |> Enum.map(fn {ip, hits} -> {ip, Enum.filter(hits, &(&1 > now - @window))} end)
      |> Enum.reject(fn {_ip, hits} -> hits == [] end)
      |> Map.new()

    %{state | rates: rates}
  end

  defp rate_limited(state, ip, now) do
    hits = Map.get(state.rates, ip, [])
    Enum.count(hits, &(&1 > now - @window)) >= @max_per_ip
  end

  defp bump(state, ip, now) do
    rates = Map.update(state.rates, ip, [now], &[now | &1])
    %{state | rates: rates}
  end

  defp hash_ip(ip) when is_binary(ip) do
    :crypto.hash(:sha256, ip)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  defp hash_ip(_), do: ""

  defp random_token do
    :crypto.strong_rand_bytes(32)
    |> Base.url_encode64(padding: false)
  end

  defp download_url(token) do
    base =
      Application.get_env(
        :junderground,
        :remote_download_url,
        "https://thejunderground.com/downloads/JawnOS-Remote-Agent-Setup.exe"
      )

    if String.contains?(base, "?"), do: base <> "&t=" <> token, else: base <> "?t=" <> token
  end
end
