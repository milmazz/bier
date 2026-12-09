defmodule Bier.PgErrorTest do
  use ExUnit.Case, async: true

  @message ~s({"code":"X1","message":"m"})
  @hint "DETAIL must be a JSON object with obligatory keys: 'status', 'headers' and optional key: 'status_text'."

  defp raised(detail) do
    %Postgrex.Error{postgres: %{pg_code: "PGRST", message: @message, detail: detail}}
  end

  test "the headers of a PGRST raise are passed on when they can be sent" do
    detail = ~s({"status":418,"headers":{"X-Ok":"1"}})

    assert {418, %{"code" => "X1", "message" => "m"}, [{"X-Ok", "1"}], nil} =
             Bier.PgError.translate(raised(detail))
  end

  test "a header that cannot be sent makes the raise a PGRST121" do
    for headers <- [
          ~s({"X Bad":"v"}),
          ~s({"X:Bad":"v"}),
          ~s({"":"v"}),
          ~s({"X-Bad":"a\\r\\nX-Injected: 1"}),
          ~s({"X-Bad":"a\\u0000b"}),
          # `getHeaders :: Map Text Text`: only a JSON string is a value
          ~s({"X-Bad":1}),
          ~s({"X-Bad":null}),
          ~s({"X-Bad":["v"]}),
          ~s({"X-Bad":{"k":"v"}})
        ] do
      detail = ~s({"status":418,"headers":#{headers}})

      assert Bier.PgError.translate(raised(detail)) ==
               {500,
                %{
                  "code" => "PGRST121",
                  "message" => "Could not parse JSON in the \"RAISE SQLSTATE 'PGRST'\" error",
                  "details" => "Invalid JSON value for DETAIL: '#{detail}'",
                  "hint" => @hint
                }, [], nil}
    end
  end
end
