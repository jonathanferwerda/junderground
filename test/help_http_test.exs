# tests-for: lib/junderground/router.ex lib/junderground/help.ex lib/junderground/rooms.ex
defmodule Junderground.HelpHttpTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias Junderground.{
    Admission,
    Auth,
    Directory,
    Help,
    Keys,
    Nonces,
    Record,
    Rooms,
    Router,
    ServerKey,
    Token
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "jg-help-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:junderground, :data_dir, dir)
    Application.put_env(:junderground, :help_handle, "help")
    Application.put_env(:junderground, :help_code_ttl, 300)
    Application.put_env(:junderground, :help_session_ttl, 600)
    ServerKey.reset()

    start_supervised!(Nonces)
    start_supervised!(Junderground.FirstContact)
    start_supervised!({Admission, data_dir: dir})
    start_supervised!({Directory, data_dir: dir})
    start_supervised!({Junderground.Lexicon, data_dir: dir})
    start_supervised!({Junderground.Rentals, data_dir: dir})
    start_supervised!({Rooms, data_dir: dir})
    start_supervised!({Help, data_dir: dir, handle: "help"})

    on_exit(fn ->
      Application.delete_env(:junderground, :help_handle)
      Application.delete_env(:junderground, :help_code_ttl)
      Application.delete_env(:junderground, :help_session_ttl)
      Application.put_env(:junderground, :data_dir, "tmp/test-data")
      ServerKey.reset()
      File.rm_rf(dir)
    end)

    {pub, priv} = Keys.generate()

    alpha =
      Record.build("register", "alpha", pub, 1, %{"name" => "Alpha House"})
      |> Keys.sign_record(priv)

    assert call(Plug.Test.conn(:post, "/v1/houses", JSON.encode!(alpha))).status == 201
    assert {:ok, _} = Admission.decide("alpha", "approved", "test", "", 0)

    # beta registers but stays pending, so it can sign but must not spend a code
    {beta_pub, beta_priv} = Keys.generate()

    beta =
      Record.build("register", "beta", beta_pub, 1, %{"name" => "Beta House"})
      |> Keys.sign_record(beta_priv)

    assert call(Plug.Test.conn(:post, "/v1/houses", JSON.encode!(beta))).status == 201

    %{priv: priv, beta_priv: beta_priv}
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

  defp mint(ip \\ {127, 0, 0, 1}) do
    conn = Plug.Test.conn(:post, "/v1/remote/help", "{}")
    call(%{conn | remote_ip: ip})
  end

  defp redeem(code, priv, handle \\ "alpha", ip \\ {127, 0, 0, 1}) do
    body = JSON.encode!(%{"code" => code})

    conn =
      Plug.Test.conn(:post, "/v1/remote/help/redeem", body)
      |> signed(body, handle, priv)
      |> then(&%{&1 | remote_ip: ip})

    call(conn)
  end

  test "an anonymous mint returns a code, a waiting room and an agent grant" do
    conn = mint()
    assert conn.status == 200
    body = JSON.decode!(conn.resp_body)

    assert body["ok"] == true
    assert body["code"] =~ ~r/\A[A-Z0-9]{8}\z/
    assert body["handle"] == "help"
    assert body["room"] =~ ~r/\Ahelp\/help-[0-9a-f]{10}\z/
    assert body["agent_ws"] =~ "/v1/rooms/help/"
    assert body["agent_ws"] =~ "?grant="
    assert String.starts_with?(body["agent_pass"], "JG1.")
    assert is_integer(body["expires"])
    assert body["expires"] > System.system_time(:second)

    [handle, room] = String.split(body["room"], "/", parts: 2)
    assert {:ok, head} = Rooms.latest(handle, room)
    assert head["record"]["policy"] == "invite"
    assert head["record"]["advertised"] == "no"

    assert {:ok, payload} = Token.verify(body["agent_pass"], ServerKey.public_b64())
    assert payload["kind"] == "help_agent"
    assert payload["sub"] == "agent@help"
    assert "join" in payload["caps"]
    assert "publish_video" in payload["caps"]
    assert {:ok, _} = Rooms.verify_grant(body["agent_pass"])
  end

  test "the agent grant is spent by its first join" do
    body = JSON.decode!(mint().resp_body)
    [_handle, room] = String.split(body["room"], "/", parts: 2)
    {:ok, payload} = Token.verify(body["agent_pass"], ServerKey.public_b64())

    assert Help.consume_agent(room, payload["jti"]) == :ok
    assert Help.consume_agent(room, payload["jti"]) == {:error, :not_found}
    assert Help.consume_agent("help-nope", payload["jti"]) == {:error, :not_found}
  end

  test "the agent grant joins the full room over the websocket" do
    body = JSON.decode!(mint().resp_body)
    {:ok, payload} = Token.verify(body["agent_pass"], ServerKey.public_b64())

    # The grant names the full room, exactly as the router passes it to
    # Help.consume_agent/2 on the agent's first join.
    assert payload["room"] == body["room"]

    start_supervised!(Junderground.Presence)
    start_supervised!(Junderground.Signaling)
    port = free_port()
    start_supervised!({Bandit, plug: Router, port: port, startup_log: false})

    uri = URI.parse(body["agent_ws"])
    client = connect(port, uri.path <> "?" <> uri.query)
    {hello, _client} = recv_text(client)
    hello = JSON.decode!(hello)

    assert hello["type"] == "hello"
    assert hello["room"] == body["room"]
    assert hello["subject"] == "agent@help"
  end

  test "an approved House redeems the code and joins with its name", %{priv: priv} do
    minted = JSON.decode!(mint().resp_body)

    conn = redeem(minted["code"], priv)
    assert conn.status == 200
    body = JSON.decode!(conn.resp_body)

    assert body["ok"] == true
    assert body["handle"] == "alpha"
    assert body["name"] == "Alpha House"
    assert body["room"] == minted["room"]
    assert body["viewer_ws"] =~ "?grant="
    assert is_integer(body["expires"])

    assert {:ok, payload} = Token.verify(body["grant"], ServerKey.public_b64())
    assert payload["kind"] == "help_viewer"
    assert payload["sub"] == "alpha"
    assert payload["name"] == "Alpha House"
    assert payload["caps"] == ["join", "subscribe"]
    assert payload["room"] == minted["room"]
    assert {:ok, _} = Rooms.verify_grant(body["grant"])
  end

  test "a code is one use", %{priv: priv} do
    code = JSON.decode!(mint().resp_body)["code"]

    assert redeem(code, priv).status == 200

    conn = redeem(code, priv)
    assert conn.status == 404
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "not_found"
  end

  test "an expired code is refused", %{priv: priv} do
    Application.put_env(:junderground, :help_code_ttl, 1)
    code = JSON.decode!(mint().resp_body)["code"]

    Process.sleep(1_100)

    conn = redeem(code, priv)
    assert conn.status == 410
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "expired"
  end

  test "a pending House is refused and the code is not spent", %{priv: priv, beta_priv: beta_priv} do
    code = JSON.decode!(mint().resp_body)["code"]

    conn = redeem(code, beta_priv, "beta")
    assert conn.status == 403
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "not_admitted"

    # The customer's code still works for the approved House.
    assert redeem(code, priv).status == 200
  end

  test "an unknown code is not found", %{priv: priv} do
    conn = redeem("ZZZZZZZZ", priv)
    assert conn.status == 404
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "not_found"
  end

  test "a bad signature is refused", %{priv: _priv} do
    code = JSON.decode!(mint().resp_body)["code"]
    {_pub, other} = Keys.generate()

    conn = redeem(code, other, "alpha")
    assert conn.status == 401
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "bad_signature"
  end

  test "mint is rate limited per address" do
    ip = {10, 9, 9, 8}

    for _ <- 1..10, do: assert(mint(ip).status == 200)

    conn = mint(ip)
    assert conn.status == 429
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "rate_limited"
  end

  test "redeem is rate limited per address" do
    ip = "10.9.9.7"

    results = for _ <- 1..20, do: Help.redeem("ZZZZZZZZ", "alpha", ip)
    assert Enum.all?(results, &match?({:error, :not_found}, &1))
    assert Help.redeem("ZZZZZZZZ", "alpha", ip) == {:error, :rate_limited}
  end

  # ---- a very small WebSocket client ------------------------------------

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp connect(port, path) do
    {:ok, sock} =
      :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], 2000)

    request = [
      "GET ",
      path,
      " HTTP/1.1\r\nHost: 127.0.0.1:",
      Integer.to_string(port),
      "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ",
      Base.encode64(:crypto.strong_rand_bytes(16)),
      "\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ]

    :ok = :gen_tcp.send(sock, request)
    {head, rest} = read_headers(sock, "")
    assert head =~ "101"
    %{sock: sock, buf: rest}
  end

  defp read_headers(sock, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      _ ->
        {:ok, data} = :gen_tcp.recv(sock, 0, 2000)
        read_headers(sock, acc <> data)
    end
  end

  defp recv_text(client) do
    {opcode, payload, client} = recv_frame(client)
    assert opcode == 1
    {payload, client}
  end

  defp recv_frame(client) do
    {<<first, second>>, client} = need(client, 2)
    len = second &&& 0x7F

    {len, client} =
      case len do
        126 ->
          {<<l::16>>, client} = need(client, 2)
          {l, client}

        127 ->
          {<<l::64>>, client} = need(client, 8)
          {l, client}

        n ->
          {n, client}
      end

    {payload, client} = need(client, len)
    {first &&& 0x0F, payload, client}
  end

  defp need(%{buf: buf} = client, n) when byte_size(buf) >= n do
    <<chunk::binary-size(n), rest::binary>> = buf
    {chunk, %{client | buf: rest}}
  end

  defp need(client, n) do
    {:ok, data} = :gen_tcp.recv(client.sock, 0, 2000)
    need(%{client | buf: client.buf <> data}, n)
  end
end
