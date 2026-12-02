defmodule Bier.HttpsListenerTest do
  @moduledoc """
  Issue #184: `router: [scheme: :https]` has to be startable.

  The option was documented, but `router` accepted only `:port` and `:scheme`,
  so there was nowhere to say which key and certificate to serve: Bandit's
  `:https` branch refused to start without them and the instance crash-looped.
  `router` now takes `keyfile` and `certfile`, and asking for `:https` without
  both is a boot error rather than a crash loop.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  # A throwaway key and a certificate for it, written out as the PEM files an
  # operator would point at. `:public_key.pkix_test_data/1` builds the chain,
  # so the test needs no `openssl`. Its defaults (a SHA-1 digest, a key TLS 1.3
  # has no signature algorithm for) are not ones a current TLS client accepts,
  # hence the explicit P-256 key and SHA-256.
  setup_all do
    modern = [digest: :sha256, key: {:namedCurve, :secp256r1}]

    %{server_config: tls} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: modern, intermediates: [], peer: modern},
        client_chain: %{root: modern, intermediates: [], peer: modern}
      })

    {key_type, key_der} = Keyword.fetch!(tls, :key)
    cert_der = Keyword.fetch!(tls, :cert)

    dir = Path.join(System.tmp_dir!(), "bier_https_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    keyfile = Path.join(dir, "key.pem")
    certfile = Path.join(dir, "cert.pem")
    File.write!(keyfile, :public_key.pem_encode([{key_type, key_der, :not_encrypted}]))
    File.write!(certfile, :public_key.pem_encode([{:Certificate, cert_der, :not_encrypted}]))

    %{keyfile: keyfile, certfile: certfile, cert_der: cert_der}
  end

  defp opts(router, extra \\ []) do
    Bier.ConformanceServer.base_opts()
    |> Keyword.merge(
      name: :"https_listener_#{System.unique_integer([:positive])}",
      router: router,
      pool_size: 2
    )
    |> Keyword.merge(extra)
  end

  # The certificate is self-made, so the client does not verify the chain; that
  # the listener serves *this* certificate is asserted separately.
  defp https_get!(port, path) do
    Req.get!("https://localhost:#{port}#{path}",
      retry: false,
      connect_options: [transport_opts: [verify: :verify_none]]
    )
  end

  defp served_certificate(port) do
    {:ok, socket} =
      :ssl.connect(~c"localhost", port, [verify: :verify_none, active: false], 5_000)

    {:ok, der} = :ssl.peercert(socket)
    :ssl.close(socket)
    der
  end

  describe "scheme: :https with a keyfile and a certfile" do
    setup ctx do
      port = TestPorts.free_port()
      admin_port = TestPorts.free_port()

      start_supervised!(
        {Bier,
         opts(
           [port: port, scheme: :https, keyfile: ctx.keyfile, certfile: ctx.certfile],
           admin_server_port: admin_port
         )}
      )

      TestPorts.wait_until_listening(port)
      TestPorts.wait_until_listening(admin_port)

      %{port: port, admin_port: admin_port}
    end

    test "serves the API over TLS, with the configured certificate", ctx do
      assert served_certificate(ctx.port) == ctx.cert_der

      assert https_get!(ctx.port, "/").status == 200
    end

    test "a plain-HTTP request to the port gets no HTTP answer", ctx do
      assert {:error, _reason} = Req.get("http://localhost:#{ctx.port}/", retry: false)
    end

    # The admin listener has always been started with the router's scheme.
    test "serves the admin listener over TLS with the same certificate", ctx do
      assert served_certificate(ctx.admin_port) == ctx.cert_der
      assert https_get!(ctx.admin_port, "/live").status == 200
      assert https_get!(ctx.admin_port, "/ready").status == 200
    end
  end

  describe "scheme: :https without its key or certificate is a boot error" do
    test "neither" do
      assert {:error, message} =
               Bier.Config.new(opts(port: 4443, scheme: :https), Bier.schema())

      assert message =~ ":https"
      assert message =~ "keyfile"
      assert message =~ "certfile"
    end

    test "only one of the two", ctx do
      for router <- [
            [port: 4443, scheme: :https, keyfile: ctx.keyfile],
            [port: 4443, scheme: :https, certfile: ctx.certfile]
          ] do
        assert {:error, message} = Bier.Config.new(opts(router), Bier.schema())
        assert message =~ "keyfile"
      end
    end

    test "start_link/1 raises instead of starting a supervisor that crash-loops" do
      assert_raise ArgumentError, ~r/keyfile/, fn ->
        Bier.start_link(opts(port: TestPorts.free_port(), scheme: :https))
      end
    end

    # Bandit resolves a relative path against an `otp_app` Bier has no option
    # for, so a relative path could never be served.
    test "a relative path is refused too", ctx do
      router = [port: 4443, scheme: :https, keyfile: "priv/key.pem", certfile: ctx.certfile]

      assert {:error, message} = Bier.Config.new(opts(router), Bier.schema())
      assert message =~ "absolute"
    end
  end

  describe "scheme: :http" do
    test "still needs neither, and ignores them when given", ctx do
      assert {:ok, _conf} = Bier.Config.new(opts(port: 4040, scheme: :http), Bier.schema())

      port = TestPorts.free_port()

      start_supervised!(
        {Bier, opts(port: port, scheme: :http, keyfile: ctx.keyfile, certfile: ctx.certfile)}
      )

      TestPorts.wait_until_listening(port)

      assert Req.get!("http://localhost:#{port}/", retry: false).status == 200
    end
  end
end
