defmodule Bier.QueryParserPropertyTest do
  @moduledoc """
  Properties of `Bier.QueryParser` over generated input.

  The conformance suite pins what PostgREST v16.6 does on the inputs someone
  wrote down. These properties cover the ones nobody wrote down: StreamData
  generates query strings and their parts, and each property states an
  invariant that must hold for all of them.

  The parser's precondition is valid UTF-8. `Bier.Plugs.ActionController` runs
  `Bier.QueryString.validate/1` before it parses and answers anything else with
  the 500 `PGRSTX00` envelope, so every generator here produces only input
  `validate/1` accepts, or the property is written as an implication on it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties
end
