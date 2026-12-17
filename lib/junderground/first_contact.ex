defmodule Junderground.FirstContact do
  @moduledoc """
  A small per-address budget for the two unauthenticated first-contact routes,
  `POST /v1/peers` and `POST /v1/houses`.

  A registration is self-signed, so anyone can post a fresh key and ask the
  switch to store a row. Ten registrations an hour per address is enough for a
  real first contact and stops a loop from filling `peers.dets` or the pending
  admission queue. The counters live in memory and reset on restart: a lost
  counter costs one extra registration, while a DETS write per request would
  hand the attacker the disk.
  """

  use GenServer

  @default_per_ip 10
  @default_window 3_600
  @default_max_ips 100_000
  @prune_seconds 60

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "`:ok` while `ip` is inside its budget, `{:error, :rate_limited}` when not."
  def allow(ip), do: GenServer.call(__MODULE__, {:allow, ip})

  @impl true
  def init(opts) do
    {:ok,
     %{
       seen: %{},
       max_per_ip: Keyword.get(opts, :max_per_ip) || @default_per_ip,
       window: Keyword.get(opts, :window) || @default_window,
       max_ips: Keyword.get(opts, :max_ips) || @default_max_ips,
       last_prune: now()
     }}
  end

  @impl true
  def handle_call({:allow, ip}, _from, state) do
    now = now()
    state = maybe_prune(state, now)
    key = hash_ip(ip)

    hits =
      state.seen
      |> Map.get(key, [])
      |> Enum.filter(&(&1 > now - state.window))

    cond do
      length(hits) >= state.max_per_ip ->
        {:reply, {:error, :rate_limited}, state}

      # A tracked address keeps its slot even at the cap; only a brand-new
      # address is refused once the map is full, so churn cannot erase the
      # history of an address that is already being counted.
      Map.has_key?(state.seen, key) or map_size(state.seen) < state.max_ips ->
        {:reply, :ok, %{state | seen: Map.put(state.seen, key, [now | hits])}}

      true ->
        {:reply, {:error, :rate_limited}, state}
    end
  end

  defp maybe_prune(state, now) do
    if now - state.last_prune >= @prune_seconds, do: prune(state, now), else: state
  end

  defp prune(state, now) do
    seen =
      state.seen
      |> Enum.map(fn {key, hits} ->
        {key, Enum.filter(hits, &(&1 > now - state.window))}
      end)
      |> Enum.reject(fn {_key, hits} -> hits == [] end)
      |> Map.new()

    %{state | seen: seen, last_prune: now}
  end

  defp hash_ip(ip) when is_binary(ip) do
    :crypto.hash(:sha256, ip)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  defp hash_ip(_ip), do: ""

  defp now, do: System.monotonic_time(:second)
end
