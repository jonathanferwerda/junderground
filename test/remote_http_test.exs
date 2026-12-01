# tests-for: lib/junderground/router.ex lib/junderground/remote.ex
defmodule Junderground.RemoteHttpTest do
  use ExUnit.Case, async: false

  alias Junderground.{Admission, Auth, Directory, Keys, Nonces, Record, Remote, Router, ServerKey}

  setup do
    dir = Path.join(System.tmp_dir!(), "jg-remote-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:junderground, :data_dir, dir)
    ServerKey.reset()

    start_supervised!(Nonces)
    start_supervised!({Admission, data_dir: dir})
    start_supervised!({Directory, data_dir: dir})
    start_supervised!({Remote, data_dir: dir})

    on_exit(fn ->
      Application.put_env(:junderground, :data_dir, "tmp/test-data")
      ServerKey.reset()
      File.rm_rf(dir)
    end)

    {pub, priv} = Keys.generate()

    record =
      Record.build("register", "alpha", pub, 1, %{"name" => "Alpha"})
      |> Keys.sign_record(priv)

    conn = call(Plug.Test.conn(:post, "/v1/houses", JSON.encode!(record)))
    assert conn.status == 201
    assert {:ok, _} = Admission.decide("alpha", "approved", "test", "", 0)

    %{pub: pub, priv: priv}
  end

  defp call(conn), do: Router.call(conn, [])

  defp signed(conn, body, handle, priv) do
    timestamp = Integer.to_string(System.system_time(:second))
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    signature =
      Auth.message(conn, body, timestamp, nonce)
      |> then(&:crypto.sign(:eddsa, :none, &1, [priv, :ed25519]))
      |> Base.encode64()

    conn
    |> Plug.Conn.put_req_header("x-jg-handle", handle)
    |> Plug.Conn.put_req_header("x-jg-timestamp", timestamp)
    |> Plug.Conn.put_req_header("x-jg-nonce", nonce)
    |> Plug.Conn.put_req_header("x-jg-signature", signature)
  end

  defp now, do: System.system_time(:second)

  defp code_body(overrides \\ %{}) do
    Map.merge(
      %{
        "code" => "ABC12345",
        "room" => "remote-abc",
        "pass" => "pass-token-value",
        "expires" => now() + 900,
        "label" => "Dana's laptop"
      },
      overrides
    )
  end

  defp register(handle, priv, body) do
    payload = JSON.encode!(body)

    call(
      signed(
        Plug.Test.conn(:post, "/v1/houses/#{handle}/remote/codes", payload),
        payload,
        handle,
        priv
      )
    )
  end

  defp redeem(code, ip \\ {127, 0, 0, 1}) do
    conn = Plug.Test.conn(:post, "/v1/remote/redeem", JSON.encode!(%{"code" => code}))
    call(%{conn | remote_ip: ip})
  end

  defp session(token, ip \\ {127, 0, 0, 1}) do
    conn = Plug.Test.conn(:get, "/v1/remote/session?t=#{token}")
    call(%{conn | remote_ip: ip})
  end

  defp token_from(download) do
    [_, token] = String.split(download, "?t=")
    token
  end

  test "a house registers a code over its signed rail", %{priv: priv} do
    conn = register("alpha", priv, code_body())
    assert conn.status == 201
    assert JSON.decode!(conn.resp_body)["ok"] == true
  end

  test "the public page redeems the code and never sees the pass", %{priv: priv} do
    assert register("alpha", priv, code_body()).status == 201

    conn = redeem("ABC12345")
    assert conn.status == 200
    body = JSON.decode!(conn.resp_body)
    assert body["ok"] == true
    assert body["download"] =~ "?t="
    refute Map.has_key?(body, "pass")
    refute Map.has_key?(body, "room")
  end

  test "the agent fetches its session with the token from the same address", %{priv: priv} do
    assert register("alpha", priv, code_body()).status == 201
    %{"download" => download} = JSON.decode!(redeem("ABC12345").resp_body)

    conn = session(token_from(download))
    assert conn.status == 200
    body = JSON.decode!(conn.resp_body)
    assert body["handle"] == "alpha"
    assert body["room"] == "remote-abc"
    assert body["pass"] == "pass-token-value"
  end

  test "a token from another address is refused", %{priv: priv} do
    assert register("alpha", priv, code_body()).status == 201
    %{"download" => download} = JSON.decode!(redeem("ABC12345", {10, 0, 0, 9}).resp_body)

    assert session(token_from(download), {10, 0, 0, 8}).status == 403
  end

  test "a code is one use", %{priv: priv} do
    assert register("alpha", priv, code_body()).status == 201
    assert redeem("ABC12345").status == 200
    assert redeem("ABC12345").status == 404
  end

  test "an expired code is refused", %{priv: priv} do
    assert register("alpha", priv, code_body(%{"expires" => now() + 1})).status == 201
    Process.sleep(1100)
    assert redeem("ABC12345").status == 404
  end

  test "an unknown code is not found" do
    assert redeem("ZZZZZZZZ").status == 404
  end

  test "the house sees the waiting session and confirms it", %{priv: priv} do
    assert register("alpha", priv, code_body()).status == 201
    assert redeem("ABC12345").status == 200

    conn = call(signed(Plug.Test.conn(:get, "/v1/houses/alpha/remote/requests"), "", "alpha", priv))
    assert conn.status == 200
    [request] = JSON.decode!(conn.resp_body)["requests"]
    assert request["code"] == "ABC12345"
    assert request["room"] == "remote-abc"
    assert request["label"] == "Dana's laptop"
    refute Map.has_key?(request, "pass")

    payload = JSON.encode!(%{})

    conn =
      call(
        signed(
          Plug.Test.conn(:post, "/v1/houses/alpha/remote/requests/ABC12345/confirm", payload),
          payload,
          "alpha",
          priv
        )
      )

    assert conn.status == 200

    conn = call(signed(Plug.Test.conn(:get, "/v1/houses/alpha/remote/requests"), "", "alpha", priv))
    assert JSON.decode!(conn.resp_body)["requests"] == []
  end

  test "registering a code needs the house signature", %{priv: _priv} do
    payload = JSON.encode!(code_body())
    conn = call(Plug.Test.conn(:post, "/v1/houses/alpha/remote/codes", payload))
    assert conn.status == 401
  end

  test "a malformed code is refused before anything is stored", %{priv: priv} do
    assert register("alpha", priv, code_body(%{"code" => "abc"})).status == 422
  end

  test "redeem is rate limited per address" do
    results = for _ <- 1..30, do: Remote.redeem("ZZZZZZZZ", "10.9.9.9")
    assert Enum.all?(results, &match?({:error, :not_found}, &1))
    assert Remote.redeem("ZZZZZZZZ", "10.9.9.9") == {:error, :rate_limited}
  end
end
