defmodule Junderground.Nonces do
  @moduledoc """
  Short-lived nonce memory for signed requests. A repeated nonce inside the
  request window is a replay and is refused.

  The store is bounded: at most `max_entries` nonces are retained (100_000 by
  default), and a new nonce is refused with `{:error, :nonce_store_full}` when
  the store is full and nothing has expired. Expired entries are pruned at most
  once every `@prune_seconds`, so a request does not walk the whole map.

  Callers must verify the signature before remembering a nonce: an unsigned or
  badly signed request must not be able to grow this store.
  """

  use GenServer

  @default_max 100_000
  @prune_seconds 30

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Remember `nonce` for `ttl` seconds; `{:error, :replay}` if already seen."
  def check(nonce, ttl) when is_binary(nonce) and byte_size(nonce) >= 16 do
    GenServer.call(__MODULE__, {:check, nonce, ttl})
  end

  def check(_nonce, _ttl), do: {:error, :bad_nonce}

  @doc "How many nonces the store currently holds (tests and monitoring)."
  def size, do: GenServer.call(__MODULE__, :size)

  @impl true
  def init(opts) do
    max = Keyword.get(opts, :max_entries) || @default_max
    {:ok, %{seen: %{}, last_prune: now(), max_entries: max}}
  end

  @impl true
  def handle_call({:check, nonce, ttl}, _from, state) do
    now = now()
    state = maybe_prune(state, now)

    cond do
      Map.has_key?(state.seen, nonce) ->
        {:reply, {:error, :replay}, state}

      map_size(state.seen) < state.max_entries ->
        {:reply, :ok, %{state | seen: Map.put(state.seen, nonce, now + ttl)}}

      true ->
        # The store was pruned at most @prune_seconds ago, so a full map means
        # the entries are still live. Refuse the new nonce rather than grow.
        {:reply, {:error, :nonce_store_full}, state}
    end
  end

  def handle_call(:size, _from, state), do: {:reply, map_size(state.seen), state}

  defp maybe_prune(state, now) do
    if now - state.last_prune >= @prune_seconds, do: prune(state, now), else: state
  end

  defp prune(state, now) do
    seen =
      state.seen
      |> Enum.reject(fn {_nonce, expires} -> expires < now end)
      |> Map.new()

    %{state | seen: seen, last_prune: now}
  end

  defp now, do: System.monotonic_time(:second)
end
