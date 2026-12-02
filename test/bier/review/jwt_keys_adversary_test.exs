defmodule Bier.Adversary2.JWTKeysAdversaryTest do
  @moduledoc """
  Adversarial probes of f065551 (`Bier.JWT.Keys`). Each test asserts what
  upstream (PostgREST v16.6 + jose-jwt `canDecodeJws`) or Bier's own moduledoc
  says should happen; a failure is a finding.
  """
  use ExUnit.Case, async: true

  alias Bier.JWT

  @claims %{"role" => "postgrest_test_author"}

  # Bier.JWT.Keys moduledoc: "A JSON object carrying `keys` or `kty` is
  # therefore never an HMAC secret, whatever is wrong with it".
  test "a JSON object whose `keys` is an object (not a list) is not an HMAC secret" do
    rsa = JOSE.JWK.generate_key({:rsa, 2048})
    secret = json(%{"keys" => public(rsa)})

    assert {:error, :jwt_invalid} = JWT.decode_and_verify(forge_hs256(secret), secret)
  end

  # jose-jwt canDecodeJws: `jwkUse jwk /= Just Enc`. An `oct` key marked for
  # encryption must not authenticate a signed token.
  test "an oct key with use=enc in a JWK Set does not verify an HS256 token" do
    raw = :crypto.strong_rand_bytes(32)
    secret = json(%{"keys" => [Map.put(oct_jwk(raw), "use", "enc")]})

    token = sign(JOSE.JWK.from_oct(raw), "HS256")
    assert {:error, :jwt_invalid} = JWT.decode_and_verify(token, secret)
  end

  # jose-jwt canDecodeJws: `algCompatible (Signed (jwsAlg hdr)) jwk` — a JWK
  # that names its `alg` only verifies that alg.
  test "an RSA JWK pinned to alg RS256 does not verify a PS256 token" do
    rsa = JOSE.JWK.generate_key({:rsa, 2048})
    secret = json(public(rsa, %{"alg" => "RS256"}))

    assert {:error, :jwt_invalid} = JWT.decode_and_verify(sign(rsa, "PS256"), secret)
  end

  # jose-jwt canDecodeJws: `keyIdCompatible (jwsKid hdr) jwk`.
  test "a token whose kid names no key of the set is rejected" do
    ec = JOSE.JWK.generate_key({:ec, "P-256"})
    secret = json(%{"keys" => [public(ec, %{"kid" => "a"})]})

    {_meta, token} =
      ec |> JOSE.JWT.sign(%{"alg" => "ES256", "kid" => "b"}, @claims) |> JOSE.JWS.compact()

    assert {:error, :jwt_invalid} = JWT.decode_and_verify(token, secret)
  end

  # PostgREST parseSecret: a text secret is
  # `SymmetricJwk bytes Nothing (Just Sig) (Just $ Signed HS256)` — HS256 only.
  @tag skip:
         "needs a decision, milmazz/bier#182: a text secret also verifies HS384/HS512; upstream allows HS256 only"
  test "a text secret does not verify an HS512 token" do
    secret = String.duplicate("k", 40)
    token = sign(JOSE.JWK.from_oct(secret), "HS512")

    assert {:error, :jwt_invalid} = JWT.decode_and_verify(token, secret)
  end

  # Bier.Config.validate_jwt_secret_not_pem/1 runs on the raw value, before
  # base64 decoding: a base64-encoded PEM public key boots as an HMAC secret.
  test "a base64-encoded PEM public key is refused like a plain one" do
    rsa = JOSE.JWK.generate_key({:rsa, 2048})
    {_meta, pem} = rsa |> JOSE.JWK.to_public() |> JOSE.JWK.to_pem()

    assert {:error, _plain} = Bier.Config.new([jwt_secret: pem], Bier.schema())

    result =
      Bier.Config.new([jwt_secret: Base.encode64(pem), jwt_secret_is_base64: true], Bier.schema())

    case result do
      {:ok, conf} ->
        # Prove the consequence: an HS256 token signed with the PUBLIC key text.
        verdict = JWT.decode_and_verify(forge_hs256(pem), conf.jwt_keys)
        flunk("base64(PEM) booted; HS256 forged with public PEM text => #{inspect(verdict)}")

      {:error, _} ->
        :ok
    end
  end

  # ---- helpers ------------------------------------------------------------

  defp public(jwk, extra \\ %{}) do
    {_kty, map} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    Map.merge(map, extra)
  end

  defp oct_jwk(secret), do: %{"kty" => "oct", "k" => Base.url_encode64(secret, padding: false)}
  defp json(term), do: Bier.json_library().encode!(term)

  defp sign(jwk, alg) do
    {_meta, token} = jwk |> JOSE.JWT.sign(%{"alg" => alg}, @claims) |> JOSE.JWS.compact()
    token
  end

  defp forge_hs256(key) do
    signing_input = b64(~s({"alg":"HS256"})) <> "." <> b64(json(@claims))
    signing_input <> "." <> b64(:crypto.mac(:hmac, :sha256, key, signing_input))
  end

  defp b64(binary), do: Base.url_encode64(binary, padding: false)
end
