defmodule Bier.JWT.Keys do
  @moduledoc """
  The verification keys a `jwt-secret` stands for, built once.

  PostgREST turns the configured secret into a JWK Set when it reads its
  configuration (`Config.hs` `parseSecret`) and hands that set to every
  verification. `build/1` is Bier's counterpart: `Bier.Config.new/2` calls it
  and stores the result as `jwt_keys`, so verifying a token never parses the
  secret again. `Bier.JWT.decode_and_verify/2` still accepts the secret's text
  and builds the keys on the spot, for callers that have no configuration.

  The secret is read as one of three things, in this order:

    * a **JWK Set** — a JSON object with a `keys` list. Every entry is a key;
      an entry that is not a usable JWK is skipped, and a set with no usable
      key verifies nothing;
    * a single **JWK** — a JSON object with `kty`;
    * anything else is the **text of an HMAC secret**.

  A JSON object carrying `keys` or `kty` is therefore never an HMAC secret,
  whatever is wrong with it: such a document is usually public, and reading its
  text as a shared secret would let anyone who has seen it mint tokens.

  ## Each key verifies only its own type's algorithms

  Every key is paired with the algorithms its `kty` can verify — `oct` with
  HS256/384/512, `RSA` with RS* and PS*, `EC` with ES*, `OKP` with EdDSA — and
  `Bier.JWT` tries a key only for a token whose `alg` is on that list. That is
  what jose-jwt's `canDecodeJws` does before PostgREST tries a key, and it is
  what keeps a public key from ever being used as an HMAC key (algorithm
  confusion): a set holding both an RSA key and an `oct` key accepts HS256, but
  only against the `oct` key.

  Treat the struct as opaque. `inspect/1` prints none of it: an HMAC key *is*
  the secret.
  """

  @hmac_algs ~w(HS256 HS384 HS512)

  @algs_by_kty %{
    "oct" => @hmac_algs,
    "RSA" => ~w(RS256 RS384 RS512 PS256 PS384 PS512),
    "EC" => ~w(ES256 ES384 ES512),
    "OKP" => ~w(EdDSA)
  }

  @derive {Inspect, only: []}
  defstruct entries: []

  @typedoc "A key and the `alg` values it may verify."
  @type entry :: {JOSE.JWK.t(), [String.t()]}

  @type t :: %__MODULE__{entries: [entry()]}

  @doc """
  Builds the keys for a configured secret (after any `jwt-secret-is-base64`
  decoding). Never fails: a secret holding no usable key yields keys that
  verify nothing.
  """
  @spec build(binary()) :: t()
  def build(secret) when is_binary(secret) do
    entries =
      case Bier.json_library().decode(secret) do
        {:ok, %{"keys" => keys}} when is_list(keys) -> Enum.flat_map(keys, &jwk_entry/1)
        {:ok, %{"kty" => _kty} = jwk} -> jwk_entry(jwk)
        _other -> [{JOSE.JWK.from_oct(secret), @hmac_algs}]
      end

    %__MODULE__{entries: entries}
  end

  @doc """
  The keys that may verify a token whose header names `alg`, in the order the
  secret listed them.
  """
  @spec for_alg(t(), String.t()) :: [JOSE.JWK.t()]
  def for_alg(%__MODULE__{entries: entries}, alg) do
    for {jwk, algs} <- entries, alg in algs, do: jwk
  end

  # A key `:jose` cannot read (a missing member, an unknown curve) verifies
  # nothing, as it did when the secret was parsed on every request and the
  # failure surfaced as an unverifiable token.
  defp jwk_entry(%{"kty" => kty} = jwk) do
    case @algs_by_kty do
      %{^kty => algs} -> [{JOSE.JWK.from_map(jwk), algs}]
      _unknown_kty -> []
    end
  rescue
    _error -> []
  end

  defp jwk_entry(_not_a_jwk), do: []
end
