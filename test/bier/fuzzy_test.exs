defmodule Bier.FuzzyTest do
  @moduledoc """
  The work bound on `Bier.Fuzzy.best_match/3` (#163).

  The bound used to be a flat 64-*byte* cap on the term, justified against the
  0.75 gate. It dropped hints PostgREST gives: a multi-byte name was refused
  well below 64 characters, and at the 0.33 gate PGRST200's relationship hint
  uses, names well past 64 characters still clear the threshold. It is now
  derived from the score itself — `score/2` can never exceed
  `shorter / longer` — so a candidate is skipped exactly when it cannot reach
  `min_score`, and no hint upstream would give is lost.
  """
  use ExUnit.Case, async: true

  alias Bier.Fuzzy

  # The pre-#163 behavior of the scoring stage, with no bound at all: what
  # `fuzzyset` returns once a candidate has been retrieved.
  defp unbounded(term, candidates, min_score) do
    normalized = String.downcase(term)

    candidates
    |> Enum.sort()
    |> Enum.map(&{Fuzzy.score(normalized, String.downcase(&1)), &1})
    |> Enum.filter(fn {score, _candidate} -> score >= min_score end)
    |> case do
      [] -> nil
      scored -> scored |> Enum.max_by(&elem(&1, 0)) |> elem(1)
    end
  end

  describe "multi-byte terms at the 0.33 gate (#163)" do
    # `"projects" <> n × U+1F600` against `projects`: 8 + 4n bytes, 8 + n
    # characters, score 1 - n/(8+n). The table is the issue's own.
    for {n, expected} <- [{14, "projects"}, {15, "projects"}, {16, "projects"}, {17, nil}] do
      test "#{n} trailing emoji (#{8 + 4 * n} bytes, #{8 + n} characters)" do
        term = "projects" <> String.duplicate("😀", unquote(n))

        assert Fuzzy.best_match(term, ["projects"], 0.33) == unquote(expected)
      end
    end
  end

  describe "terms longer than 64 characters" do
    test "still match a long identifier at the 0.75 gate" do
      identifier = String.duplicate("a", 63)

      assert Fuzzy.best_match(identifier <> "bb", [identifier, "items"], 0.75) == identifier
    end

    test "still match at the 0.33 gate" do
      identifier = String.duplicate("a", 40)

      assert Fuzzy.best_match(identifier <> String.duplicate("b", 60), [identifier], 0.33) ==
               identifier
    end
  end

  describe "the work bound" do
    # An identifier is at most 63 characters, so nothing can score above
    # 63 / length(term). Past that the term is scored against nothing — and
    # unconditionally, like the cap it replaces: the candidates below are not
    # identifiers and would match exactly.
    test "0.75 gate: 84 characters can still clear it, 85 cannot" do
      reachable = String.duplicate("a", 84)
      unreachable = String.duplicate("a", 85)

      assert Fuzzy.best_match(reachable, [reachable], 0.75) == reachable
      assert Fuzzy.best_match(unreachable, [unreachable], 0.75) == nil
    end

    test "0.33 gate: 190 characters can still clear it, 191 cannot" do
      reachable = String.duplicate("a", 190)
      unreachable = String.duplicate("a", 191)

      assert Fuzzy.best_match(reachable, [reachable], 0.33) == reachable
      assert Fuzzy.best_match(unreachable, [unreachable], 0.33) == nil
    end

    test "a huge term is answered without scoring anything" do
      term = String.duplicate("a", 1_000_000)
      candidates = for n <- 1..500, do: String.duplicate("a", 63 - rem(n, 20))

      {micros, result} = :timer.tc(fn -> Fuzzy.best_match(term, candidates, 0.33) end)

      assert result == nil
      # Scoring this for real is ~3e10 cell updates; the bound makes it a
      # length check. Generous enough for a loaded CI runner.
      assert micros < 1_000_000
    end
  end

  describe "skipping out-of-reach candidates never changes the answer" do
    test "agrees with unbounded scoring across lengths and both gates" do
      :rand.seed(:exsss, {163, 163, 163})
      alphabet = ~c"abcdeé😀_"

      random_name = fn max ->
        for _ <- 1..:rand.uniform(max), into: "", do: <<Enum.random(alphabet)::utf8>>
      end

      for _ <- 1..400 do
        candidates = for _ <- 1..8, do: random_name.(20)
        seed = Enum.random(candidates)

        term =
          Enum.random([seed <> random_name.(30), random_name.(40), seed, String.upcase(seed)])

        for min_score <- [0.33, 0.75] do
          assert Fuzzy.best_match(term, candidates, min_score) ==
                   unbounded(term, candidates, min_score),
                 "term=#{inspect(term)} candidates=#{inspect(candidates)} min=#{min_score}"
        end
      end
    end
  end
end
