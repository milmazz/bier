defmodule Bier.Adversary2.JWTKeysRequestPathTest do
  @moduledoc """
  f065551 claims `Bier.Config` builds `jwt_keys` once "so verifying a token
  never parses the secret again". Trace `Bier.JWT.Keys.build/1` across real
  HTTP requests to see whether the request path uses the prebuilt keys.

  Also: the PEM refusal does not catch the base64-DER public key form that
  e.g. Keycloak's admin console hands out.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  test "a request does not rebuild the JWT keys (cache disabled)" do
    secret = String.duplicate("s", 40)
    port = TestPorts.free_port()
    name = :"adv2_jwt_keys_path_#{System.unique_integer([:positive])}"

    opts =
      Keyword.merge(Bier.ConformanceServer.base_opts(),
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        jwt_secret: secret,
        jwt_cache_max_entries: 0
      )

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(port)

    token =
      JOSE.JWK.from_oct(secret)
      |> JOSE.JWT.sign(%{"alg" => "HS256"}, %{"role" => "postgrest_test_author"})
      |> JOSE.JWS.compact()
      |> elem(1)

    :erlang.trace_pattern({Bier.JWT.Keys, :build, 1}, true, [:local])
    :erlang.trace(:all, true, [:call])

    try do
      for _ <- 1..3 do
        resp =
          Req.get!("http://127.0.0.1:#{port}/",
            headers: [{"authorization", "Bearer " <> token}],
            retry: false
          )

        assert resp.status in 200..299
      end
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern({Bier.JWT.Keys, :build, 1}, false, [:local])
    end

    builds = collect_builds(0)
    IO.puts("Bier.JWT.Keys.build/1 calls during 3 authenticated requests: #{builds}")
    assert builds == 0
  end

  test "a base64-DER RSA public key (the Keycloak console form) is refused as jwt_secret" do
    rsa = JOSE.JWK.generate_key({:rsa, 2048})
    {_meta, pem} = rsa |> JOSE.JWK.to_public() |> JOSE.JWK.to_pem()

    der_b64 =
      pem
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, "-----"))
      |> Enum.join()

    case Bier.Config.new([jwt_secret: der_b64], Bier.schema()) do
      {:ok, conf} ->
        claims = Bier.json_library().encode!(%{"role" => "postgrest_test_author"})
        input = b64(~s({"alg":"HS256"})) <> "." <> b64(claims)
        forged = input <> "." <> b64(:crypto.mac(:hmac, :sha256, der_b64, input))
        verdict = Bier.JWT.decode_and_verify(forged, conf.jwt_keys)

        flunk(
          "public key (base64 DER) booted as an HMAC secret; forged HS256 => #{inspect(verdict)}"
        )

      {:error, _} ->
        :ok
    end
  end

  defp b64(binary), do: Base.url_encode64(binary, padding: false)

  defp collect_builds(n) do
    receive do
      {:trace, _pid, :call, {Bier.JWT.Keys, :build, _args}} -> collect_builds(n + 1)
    after
      200 -> n
    end
  end
end
