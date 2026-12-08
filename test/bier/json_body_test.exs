defmodule Bier.JsonBodyTest do
  use ExUnit.Case, async: true

  test "decodes what the configured library decodes, to the same terms" do
    assert Bier.JsonBody.decode(~s({"a": [1, 2.5, null, "x"]})) ==
             {:ok, %{"a" => [1, 2.5, nil, "x"]}}

    assert Bier.JsonBody.decode(~s( [{"a": 1}]\n)) == {:ok, [%{"a" => 1}]}
  end

  test "a number no float can hold does not fail the body" do
    # What the number decodes to is OTP's normalized token, which nothing may
    # rely on: only that it is there, and is not a float.
    assert {:ok, %{"id" => 2, "label" => label}} =
             Bier.JsonBody.decode(~s({"id": 2, "label": 1.5e400}))

    assert is_binary(label)

    assert {:ok, [%{"n" => n}]} = Bier.JsonBody.decode(~s([{"n": -1e999}]))
    assert is_binary(n)
  end

  test "what is not JSON is an error, with or without such a number in it" do
    for raw <- ["", "{", ~s({"a": 1} x), ~s({"a": 1e}), ~s({"a": 01}), ~s({"a": 1e400} x)] do
      assert {:error, _} = Bier.JsonBody.decode(raw), "accepted: #{inspect(raw)}"
    end

    assert {:error, _} = Bier.JsonBody.decode(<<"{\"a\": \"", 0xFF, "\"}">>)
  end
end
