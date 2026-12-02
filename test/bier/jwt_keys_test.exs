defmodule Bier.JWTKeysTest do
  @moduledoc """
  Issue #182: what key material a `jwt_secret` turns into.

  A JWK Set has to be tried key by key (rotation, an IdP document that leads
  with an encryption key), each key with the algorithms its own `kty` can
  verify; a `kty: "oct"` JWK is an HMAC key; a PEM text is refused at boot
  rather than silently used as an HMAC secret; and the keys are built once,
  when the configuration is validated, not on every verification.
  """
  use ExUnit.Case, async: true

  alias Bier.JWT

  @claims %{"role" => "postgrest_test_author"}

  describe "a JWK Set is tried key by key" do
    test "a token signed by the second key verifies (two keys during a rotation)" do
      old = ec_key()
      new = ec_key()
      secret = jwk_set([public(old), public(new)])

      assert {:ok, %{role: "postgrest_test_author"}} = JWT.verify(sign(new, "ES256"), secret, nil)
      assert {:ok, %{role: "postgrest_test_author"}} = JWT.verify(sign(old, "ES256"), secret, nil)
    end

    test "a token signed by the signing key verifies when an encryption key leads the set" do
      encryption = ec_key()
      signing = ec_key()

      secret =
        jwk_set([public(encryption, %{"use" => "enc"}), public(signing, %{"use" => "sig"})])

      assert {:ok, %{role: "postgrest_test_author"}} =
               JWT.verify(sign(signing, "ES256"), secret, nil)
    end

    test "keys of different types sit in one set, each verifying its own algorithms" do
      ec = ec_key()
      rsa = rsa_key()
      secret = jwk_set([public(ec), public(rsa)])

      assert {:ok, _} = JWT.verify(sign(ec, "ES256"), secret, nil)
      assert {:ok, _} = JWT.verify(sign(rsa, "RS256"), secret, nil)
      assert {:ok, _} = JWT.verify(sign(rsa, "PS256"), secret, nil)
    end

    test "a token signed by a key that is not in the set is rejected" do
      secret = jwk_set([public(ec_key()), public(ec_key())])

      assert {:error, :jwt_invalid} = JWT.verify(sign(ec_key(), "ES256"), secret, nil)
    end

    test "an entry that is not a usable JWK is skipped, not fatal" do
      signing = ec_key()

      secret =
        jwk_set([
          "not a key",
          %{"kty" => "EC", "crv" => "P-256"},
          %{"kty" => "nope"},
          public(signing)
        ])

      assert {:ok, _} = JWT.verify(sign(signing, "ES256"), secret, nil)
    end

    # A JSON object with a `keys` list is a JWK Set whatever is in the list. An
    # empty one verifies nothing; reading its text as an HMAC secret instead
    # would accept a token anyone who has seen the (public) document can mint.
    test "an empty set verifies nothing, and its text is never an HMAC secret" do
      secret = json(%{"keys" => [], "comment" => "padding past the 32-byte minimum"})

      assert {:error, :jwt_invalid} = JWT.verify(forge_hs256(secret), secret, nil)
    end
  end

  describe ~s(a "kty": "oct" JWK is an HMAC key) do
    @hmac_secret "reallyreallyreallyreallyverysafe"

    test "HS256, HS384 and HS512 tokens verify against the secret given as a JWK" do
      secret = json(oct_jwk(@hmac_secret))

      for alg <- ~w(HS256 HS384 HS512) do
        token = sign(JOSE.JWK.from_oct(@hmac_secret), alg)

        assert {:ok, %{role: "postgrest_test_author"}} = JWT.verify(token, secret, nil),
               "#{alg} token rejected"
      end
    end

    test "inside a JWK Set too" do
      secret = jwk_set([public(ec_key()), oct_jwk(@hmac_secret)])

      assert {:ok, _} = JWT.verify(sign(JOSE.JWK.from_oct(@hmac_secret), "HS256"), secret, nil)
    end

    test "a token signed with a different secret is rejected" do
      secret = json(oct_jwk(@hmac_secret))
      other = JOSE.JWK.from_oct("a-different-but-equally-long-secret")

      assert {:error, :jwt_invalid} = JWT.verify(sign(other, "HS256"), secret, nil)
    end

    # The JWK's own JSON text is not the key: `k` is.
    test "the JWK document's text is not the HMAC key" do
      secret = json(oct_jwk(@hmac_secret))

      assert {:error, :jwt_invalid} = JWT.verify(forge_hs256(secret), secret, nil)
    end
  end

  # The 32-byte minimum on a text secret measures the key. On a JWK it has to
  # measure `k`, not the JSON around it: the document is always longer than 32
  # bytes, so an empty `k` (a template whose variable was never set) used to
  # boot, and anyone could then sign a token with the empty key.
  describe ~s(an "oct" JWK's key is held to the text secret's 32-byte minimum) do
    test "an empty key is refused at boot" do
      secret = json(%{"kty" => "oct", "kid" => "primary-2026", "k" => ""})

      assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
      assert message =~ "oct"
      assert message =~ "32 bytes"
    end

    test "a key one byte short is refused, a 32-byte one boots" do
      short = json(oct_jwk(String.duplicate("k", 31)))
      enough = json(oct_jwk(String.duplicate("k", 32)))

      assert {:error, message} = Bier.Config.new([jwt_secret: short], Bier.schema())
      assert message =~ "32 bytes"
      assert {:ok, _conf} = Bier.Config.new([jwt_secret: enough], Bier.schema())
    end

    test "inside a JWK Set, beside a key that is fine" do
      secret = jwk_set([public(ec_key()), oct_jwk("short")])

      assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
      assert message =~ "32 bytes"
    end

    test "under jwt_secret_is_base64, on the decoded document" do
      secret = Base.encode64(json(oct_jwk("short")))

      assert {:error, message} =
               Bier.Config.new([jwt_secret: secret, jwt_secret_is_base64: true], Bier.schema())

      assert message =~ "32 bytes"
    end

    # A base64 text secret is measured before decoding, as upstream does, so
    # its decoded bytes may be fewer than 32. That rule is not this one.
    test "a text secret is still measured as text" do
      secret = Base.encode64(:crypto.strong_rand_bytes(24))

      assert {:ok, _conf} =
               Bier.Config.new([jwt_secret: secret, jwt_secret_is_base64: true], Bier.schema())
    end
  end

  describe "each key carries the algorithms of its own type" do
    # Algorithm confusion: a public key is public, so an HS256 token signed
    # with its text must never verify — including when the set also holds a
    # genuine HMAC key, which makes HS256 an algorithm the set accepts.
    test "a public key's text is not an HMAC key, even beside an oct key" do
      ec = ec_key()
      set = jwk_set([public(ec), oct_jwk("reallyreallyreallyreallyverysafe")])

      assert {:error, :jwt_invalid} = JWT.verify(forge_hs256(set), set, nil)
      assert {:error, :jwt_invalid} = JWT.verify(forge_hs256(json(public(ec))), set, nil)
    end

    test "an oct key does not verify an asymmetric token, nor an EC key an RSA one" do
      rsa = rsa_key()

      assert {:error, :jwt_invalid} =
               JWT.verify(
                 sign(rsa, "RS256"),
                 json(oct_jwk("reallyreallyreallyreallyverysafe")),
                 nil
               )

      assert {:error, :jwt_invalid} = JWT.verify(sign(rsa, "RS256"), json(public(ec_key())), nil)
    end
  end

  describe "a PEM key is refused at boot" do
    @pem """
    -----BEGIN PUBLIC KEY-----
    MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEEVs/o5+uQbTjL3chynL4wXgUg2R9
    q9UU8I5mEovUf86QZ7kOBIjJwqnzD1omageEHWwHdBO6B+dFabmdT9POxg==
    -----END PUBLIC KEY-----
    """

    test "with a message that points at the JWK form" do
      assert {:error, message} = Bier.Config.new([jwt_secret: @pem], Bier.schema())
      assert message =~ "PEM"
      assert message =~ "JWK"
    end

    test "whatever leads it: whitespace, or another PEM label" do
      for secret <- ["\n  " <> @pem, String.replace(@pem, "PUBLIC KEY", "RSA PUBLIC KEY")] do
        assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
        assert message =~ "PEM"
      end
    end

    # The key itself, however it is spelled. Identity providers hand out the
    # bare base64 of the DER in either alphabet, and `jwt_secret_is_base64`
    # over that leaves the DER bytes as the secret.
    test "without its armor: the base64 of the DER, in either alphabet" do
      der = der(@pem)

      for secret <- [
            Base.encode64(der),
            Base.url_encode64(der),
            Base.url_encode64(der, padding: false)
          ] do
        assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
        assert message =~ "PEM"
      end
    end

    test "without its armor, under jwt_secret_is_base64" do
      for secret <- [Base.encode64(der(@pem)), Base.url_encode64(der(@pem), padding: false)] do
        assert {:error, message} =
                 Bier.Config.new([jwt_secret: secret, jwt_secret_is_base64: true], Bier.schema())

        assert message =~ "PEM"
      end
    end

    # What may come before the first block is not part of the key: a
    # byte-order mark, or the attributes `openssl` prints above it.
    test "behind a byte-order mark or a text preamble" do
      for secret <- [
            "﻿" <> @pem,
            "Bag Attributes\n    localKeyID: 01 02\nKey Attributes: <No Attributes>\n" <> @pem
          ] do
        assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
        assert message =~ "PEM"
      end
    end

    # `Bier.start_link/1` validates through `new!/2` before starting anything.
    test "new!/2 raises it" do
      assert_raise ArgumentError, ~r/PEM/, fn ->
        Bier.Config.new!([jwt_secret: @pem], Bier.schema())
      end
    end

    test "a secret that merely contains the marker further in is still accepted" do
      secret = "a-long-shared-secret -----BEGIN is just text here"

      assert {:ok, _conf} = Bier.Config.new([jwt_secret: secret], Bier.schema())
    end
  end

  describe "the keys are built once, with the configuration" do
    test "Bier.Config carries them, and they verify without the secret's text" do
      signing = ec_key()

      conf =
        Bier.Config.new!(
          [jwt_secret: jwk_set([public(ec_key()), public(signing)])],
          Bier.schema()
        )

      assert is_struct(conf.jwt_keys, Bier.JWT.Keys)

      assert {:ok, %{"role" => "postgrest_test_author"}, _claims_json} =
               JWT.decode_and_verify(sign(signing, "ES256"), conf.jwt_keys)

      assert {:ok, %{role: "postgrest_test_author"}} =
               JWT.verify(sign(signing, "ES256"), conf.jwt_keys, nil)
    end

    test "no secret, no keys" do
      assert Bier.Config.new!([], Bier.schema()).jwt_keys == nil
    end

    test "a base64 secret's keys are built from the decoded bytes" do
      raw = :crypto.strong_rand_bytes(32)

      conf =
        Bier.Config.new!(
          [jwt_secret: Base.encode64(raw), jwt_secret_is_base64: true],
          Bier.schema()
        )

      assert {:ok, _claims, _json} =
               JWT.decode_and_verify(sign(JOSE.JWK.from_oct(raw), "HS256"), conf.jwt_keys)
    end

    # An HMAC key *is* the secret, so the built keys must be as unprintable
    # as `jwt_secret` itself.
    test "inspecting them, or the configuration, does not print an HMAC secret" do
      secret = String.duplicate("s3cr3t-jwt-", 4)
      conf = Bier.Config.new!([jwt_secret: secret], Bier.schema())

      refute inspect(conf.jwt_keys, limit: :infinity, printable_limit: :infinity) =~ secret
      refute inspect(conf, limit: :infinity, printable_limit: :infinity) =~ secret
    end
  end

  # ---- helpers ------------------------------------------------------------

  defp ec_key, do: JOSE.JWK.generate_key({:ec, "P-256"})
  defp rsa_key, do: JOSE.JWK.generate_key({:rsa, 2048})

  defp public(jwk, extra \\ %{}) do
    {_kty, map} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    Map.merge(map, extra)
  end

  # The DER bytes a PEM block armors.
  defp der(pem) do
    pem
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "-----"))
    |> Enum.join()
    |> Base.decode64!()
  end

  defp oct_jwk(secret), do: %{"kty" => "oct", "k" => Base.url_encode64(secret, padding: false)}

  defp jwk_set(keys), do: json(%{"keys" => keys})

  defp json(term), do: Bier.json_library().encode!(term)

  defp sign(jwk, alg) do
    {_meta, token} = jwk |> JOSE.JWT.sign(%{"alg" => alg}, @claims) |> JOSE.JWS.compact()
    token
  end

  # An HS256 token signed with `key` used verbatim as the HMAC secret.
  defp forge_hs256(key) do
    signing_input = b64(~s({"alg":"HS256"})) <> "." <> b64(json(@claims))
    signing_input <> "." <> b64(:crypto.mac(:hmac, :sha256, key, signing_input))
  end

  defp b64(binary), do: Base.url_encode64(binary, padding: false)
end
