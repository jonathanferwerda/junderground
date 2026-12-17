# tests-for: lib/junderground/nonces.ex lib/junderground/auth.ex lib/junderground/admin.ex lib/junderground/peers.ex lib/junderground/first_contact.ex lib/junderground/router.ex lib/junderground/directory.ex lib/junderground/admission.ex lib/junderground/applications.ex lib/junderground/remote.ex lib/junderground/server_key.ex lib/junderground/rooms.ex lib/junderground/rentals.ex lib/junderground/help.ex lib/junderground/lexicon.ex
defmodule Junderground.SecurityHardeningTest do
  use ExUnit.Case, async: false

  alias Junderground.{
    Admin,
    Admission,
    Applications,
    Auth,
    Directory,
    FirstContact,
    Keys,
    Nonces,
    Peers,
    Record,
    Remote,
    Router,
    ServerKey
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "jg-hardening-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:junderground, :data_dir, dir)
    Application.put_env(:junderground, :admin_keys, [])
    ServerKey.reset()

    on_exit(fn ->
      Application.put_env(:junderground, :data_dir, "tmp/test-data")
      Application.put_env(:junderground, :admin_keys, [])
      ServerKey.reset()
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  defp call(conn), do: Router.call(conn, [])

  defp house(handle, pub, priv) do
    Record.build("register", handle, pub, 1, %{"name" => String.capitalize(handle)})
    |> Keys.sign_record(priv)
  end

  defp peer_record(name, url, pub, priv) do
    %{
      "format" => "junderground-peer",
      "version" => 1,
      "name" => name,
      "url" => url,
      "pubkey" => pub,
      "seq" => 1,
      "issued" => System.system_time(:second)
    }
    |> Keys.sign_record(priv)
  end

  defp signed(conn, body, header, key, priv, nonce) do
    timestamp = Integer.to_string(System.system_time(:second))

    sig =
      Auth.message(conn, body, timestamp, nonce)
      |> then(&:crypto.sign(:eddsa, :none, &1, [priv, :ed25519]))
      |> Base.encode64()

    conn
    |> Plug.Conn.put_req_header(header, key)
    |> Plug.Conn.put_req_header("x-jg-timestamp", timestamp)
    |> Plug.Conn.put_req_header("x-jg-nonce", nonce)
    |> Plug.Conn.put_req_header("x-jg-signature", sig)
  end

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  # ---- finding 7: nonce is remembered only after the signature verifies ----

  test "a house request with a bad signature does not consume a nonce", %{dir: dir} do
    start_supervised!({Nonces, max_entries: 10})
    start_supervised!({Admission, data_dir: dir})
    start_supervised!({Directory, data_dir: dir})

    {pub, priv} = Keys.generate()
    {_other_pub, other_priv} = Keys.generate()
    assert {:ok, _} = Directory.register(house("alpha", pub, priv))

    conn =
      Plug.Test.conn(:get, "/v1/houses/alpha")
      |> signed("", "x-jg-handle", "alpha", other_priv, nonce())

    assert {:error, :bad_signature} = Auth.verify(conn, "")
    assert Nonces.size() == 0
  end

  test "an admin request with a bad signature does not consume a nonce" do
    start_supervised!({Nonces, max_entries: 10})

    {admin_pub, _admin_priv} = Keys.generate()
    {_other_pub, other_priv} = Keys.generate()
    Application.put_env(:junderground, :admin_keys, [admin_pub])

    body = "{}"

    conn =
      Plug.Test.conn(:get, "/v1/admin/peers")
      |> signed(body, "x-jg-admin", admin_pub, other_priv, nonce())

    assert {:error, :bad_signature} = Admin.verify(conn, body)
    assert Nonces.size() == 0
  end

  test "a peer request with a bad signature does not consume a nonce", %{dir: dir} do
    start_supervised!({Nonces, max_entries: 10})
    start_supervised!({Peers, data_dir: dir})

    {pub, priv} = Keys.generate()
    {_other_pub, other_priv} = Keys.generate()
    assert {:ok, %{id: id}} = Peers.register(peer_record("Far", "https://far.example", pub, priv))
    assert {:ok, _} = Peers.decide(id, "approved", "test", "", 0)

    body = "{}"

    conn =
      Plug.Test.conn(:post, "/v1/mirror")
      |> signed(body, "x-jg-peer", pub, other_priv, nonce())

    assert {:error, :bad_signature} = Peers.verify(conn, body)
    assert Nonces.size() == 0
  end

  test "a valid signed request is accepted once and its replay is refused", %{dir: dir} do
    start_supervised!({Nonces, max_entries: 10})
    start_supervised!({Admission, data_dir: dir})
    start_supervised!({Directory, data_dir: dir})

    {pub, priv} = Keys.generate()
    assert {:ok, _} = Directory.register(house("alpha", pub, priv))

    nonce = nonce()

    conn =
      Plug.Test.conn(:get, "/v1/houses/alpha")
      |> signed("", "x-jg-handle", "alpha", priv, nonce)

    assert {:ok, %{handle: "alpha"}} = Auth.verify(conn, "")
    assert Nonces.size() == 1
    assert {:error, :replay} = Auth.verify(conn, "")
  end

  test "the nonce store refuses a new nonce at its cap but keeps the ones it has" do
    start_supervised!({Nonces, max_entries: 2})

    first = nonce()
    second = nonce()
    third = nonce()

    assert Nonces.check(first, 300) == :ok
    assert Nonces.check(second, 300) == :ok
    assert Nonces.check(third, 300) == {:error, :nonce_store_full}
    assert Nonces.size() == 2
    assert Nonces.check(first, 300) == {:error, :replay}
  end

  # ---- finding 8: first-contact budgets and pending caps -------------------

  test "the house first-contact route is limited per address", %{dir: dir} do
    start_supervised!({FirstContact, max_per_ip: 2, window: 3_600})
    start_supervised!({Admission, data_dir: dir})
    start_supervised!({Directory, data_dir: dir})

    for handle <- ["alpha", "beta"] do
      {pub, priv} = Keys.generate()
      conn = call(Plug.Test.conn(:post, "/v1/houses", JSON.encode!(house(handle, pub, priv))))
      assert conn.status == 201
    end

    {pub, priv} = Keys.generate()
    conn = call(Plug.Test.conn(:post, "/v1/houses", JSON.encode!(house("gamma", pub, priv))))

    assert conn.status == 429
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "rate_limited"
  end

  test "the peer first-contact route is limited per address", %{dir: dir} do
    start_supervised!({FirstContact, max_per_ip: 1, window: 3_600})
    start_supervised!({Peers, data_dir: dir})

    {pub, priv} = Keys.generate()
    body = JSON.encode!(peer_record("Far", "https://far.example", pub, priv))
    assert call(Plug.Test.conn(:post, "/v1/peers", body)).status == 201

    {pub, priv} = Keys.generate()
    body = JSON.encode!(peer_record("Near", "https://near.example", pub, priv))
    conn = call(Plug.Test.conn(:post, "/v1/peers", body))

    assert conn.status == 429
    assert JSON.decode!(conn.resp_body)["error"]["code"] == "rate_limited"
  end

  test "a full pending queue refuses another house", %{dir: dir} do
    start_supervised!({Admission, data_dir: dir, max_pending: 1})
    start_supervised!({Directory, data_dir: dir})

    {pub, priv} = Keys.generate()
    {other_pub, other_priv} = Keys.generate()

    assert {:ok, _} = Directory.register(house("alpha", pub, priv))
    assert {:error, :queue_full} = Directory.register(house("beta", other_pub, other_priv))
    assert {:error, :not_found} = Directory.latest("beta")
  end

  test "a full pending queue still admits an administrator crest", %{dir: dir} do
    {admin_pub, _admin_priv} = Keys.generate()
    Application.put_env(:junderground, :admin_keys, [admin_pub])
    start_supervised!({Admission, data_dir: dir, max_pending: 1})

    {pub, _priv} = Keys.generate()
    assert {:ok, %{"status" => "pending"}} = Admission.pending("alpha", pub)
    assert {:error, :queue_full} = Admission.pending("beta", pub)
    assert {:ok, %{"status" => "approved"}} = Admission.pending("adminhouse", admin_pub)
  end

  test "a full pending peer queue refuses another peer", %{dir: dir} do
    start_supervised!({Peers, data_dir: dir, max_pending: 1})

    {pub, priv} = Keys.generate()
    {other_pub, other_priv} = Keys.generate()

    assert {:ok, %{status: "pending"}} =
             Peers.register(peer_record("Far", "https://far.example", pub, priv))

    assert {:error, :queue_full} =
             Peers.register(peer_record("Near", "https://near.example", other_pub, other_priv))
  end

  # ---- finding 9: private data directory and DETS files --------------------

  test "the data directory and sensitive stores are private", %{dir: dir} do
    if unix?() do
      start_supervised!({Applications, data_dir: dir})
      start_supervised!({Remote, data_dir: dir})
      start_supervised!({Admission, data_dir: dir})
      start_supervised!({Directory, data_dir: dir})
      start_supervised!({Peers, data_dir: dir})

      assert mode(dir) == 0o700

      for name <- [
            "applications.dets",
            "remote.dets",
            "admission.dets",
            "houses.dets",
            "peers.dets"
          ] do
        assert mode(Path.join(dir, name)) == 0o600
      end
    end
  end

  test "the server key's directory and key are private", %{dir: dir} do
    if unix?() do
      assert is_binary(ServerKey.public_b64())
      assert mode(dir) == 0o700
      assert mode(Path.join(dir, "server.key")) == 0o600
    end
  end

  defp unix?, do: match?({:unix, _}, :os.type())

  defp mode(path) do
    %File.Stat{mode: mode} = File.stat!(path)
    Bitwise.band(mode, 0o777)
  end
end
