defmodule Bier.CLI.DbSettableKeysTest do
  @moduledoc """
  The keys Bier reads from the in-database config source are upstream's
  `dbSettingsNames`, less the two it does not implement (#155).

  `spec/spec/config.yaml` records that list (`reloadable_keys`), pinned to the
  same `Config/Database.hs` the comment above `@db_settable_keys` cites. A
  claim that nothing in `spec/` pinned it once went unchecked for a long time;
  this makes the two lists disagree loudly instead — in particular after a
  `spec/` re-sync that picks up a change to upstream's list.
  """
  use ExUnit.Case, async: true

  # In upstream's list, deliberately not in Bier's: neither key exists here.
  @upstream_only ~w(db_pre_config db_hoisted_tx_settings)

  test "db_settings_names/0 is the spec's reloadable_keys, less the upstream-only keys" do
    {:ok, spec} = YamlElixir.read_from_file("spec/spec/config.yaml")
    reloadable = find(spec, "reloadable_keys")

    assert is_list(reloadable) and reloadable != []
    # The exemptions are real: both names are still in upstream's list.
    assert @upstream_only -- reloadable == []

    expected = for key <- reloadable -- @upstream_only, do: "pgrst." <> key
    assert Enum.sort(Bier.CLI.Config.db_settings_names()) == Enum.sort(expected)
  end

  # The key sits a few levels down in the document; find it wherever it is.
  defp find(%{} = map, key) do
    case map do
      %{^key => value} -> value
      _ -> Enum.find_value(Map.values(map), &find(&1, key))
    end
  end

  defp find(list, key) when is_list(list), do: Enum.find_value(list, &find(&1, key))
  defp find(_other, _key), do: nil
end
