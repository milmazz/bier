defmodule Bier.Fuzzy do
  @moduledoc """
  Approximate name matching for PostgREST's "Perhaps you meant …" hints.

  PostgREST keeps a `FuzzySet` per exposed schema (`SchemaCache.dbTablesFuzzyIndex`)
  and asks it for the single best match above a minimum score
  (`getFuzzyHint`, `Error.hs#L400`, `minScore = 0.75` for table and procedure
  names). The `fuzzyset` package scores a candidate by edit distance normalized
  against the longer of the two names, which is what `score/2` computes: an
  8-character name one edit away scores `1 - 1/8 = 0.875` and clears the
  threshold, while four edits away scores `0.5` and does not.

  Matching is case-insensitive, mirroring the normalization `FuzzySet` applies
  before indexing.

  ## Fidelity: score yes, retrieval no

  `score/2` is the function `fuzzyset` actually returns. `Fuzzy.fromList` builds
  a `defaultSet = emptySet 2 3 True`, and with `useLevenshtein = True` the gram
  cosine is only a candidate *pre-filter* — the returned score is replaced by
  `levenshteinNorm` over the lowercased strings, which is exactly what `score/2`
  computes.

  What is not reproduced is the retrieval stage that runs before that
  rescoring: upstream only ever scores candidates sharing an n-gram with the
  term, consults gram size 2 only when size 3 yields nothing, and truncates to
  the top 50 by cosine. All three make upstream *stricter*, so this module can
  offer a hint where upstream stays silent, never the reverse. The gap widens
  as `min_score` falls — it is negligible at the 0.75 table/procedure gate and
  reachable in principle at the 0.33 gate `no_rel_between_hint/3` uses.

  ## Cost bound

  Upstream has no length limit; this module needs one, because it scores a
  request-supplied name against every candidate on each miss. `best_match/3`
  skips exactly the work that cannot produce a hint — see its documentation —
  so the bound never costs a hint upstream would have given.
  """

  # The longest name a candidate can be: PostgreSQL identifiers stop at
  # NAMEDATALEN-1 = 63 bytes, hence at most 63 characters.
  #
  # Scoring is O(|term| · |candidate|) per candidate and `term` is
  # request-supplied — an unknown relation or routine name straight off the
  # URL — where upstream amortizes the work in a prebuilt `FuzzySet`, so the
  # per-404 cost has to be bounded here (#102). The bound is derived from the
  # score rather than picked: the edit distance is at least the difference in
  # length, so no pair can score above `shorter / longer` (`ceiling/2`).
  #
  #   * A candidate whose ceiling against the term is below `min_score` is
  #     skipped without scoring. That is exact — it could not have matched.
  #   * A term so long that even a 63-character candidate's ceiling is below
  #     `min_score` is scored against nothing at all: past `63 / min_score`
  #     characters (84 at the 0.75 gate, 190 at the 0.33 gate). This is what
  #     makes the bound hard rather than dependent on the candidates.
  #
  # Neither drops a hint upstream would give. The flat 64-byte cap this
  # replaces did: it counted bytes while `score/2` counts characters, and it
  # was sized against the 0.75 gate alone (#163).
  @max_identifier_length 63

  @doc """
  The best-scoring candidate for `term`, or `nil` when none reaches `min_score`.

  Ties are broken by candidate name so the hint is stable across schema-cache
  reloads (a `FuzzySet` is likewise deterministic, but its insertion order is
  not something Bier's introspection guarantees).

  Candidates are assumed to be PostgreSQL identifiers, at most
  #{@max_identifier_length} characters long. A `term` too long for any such
  candidate to reach `min_score` — more than `#{@max_identifier_length} /
  min_score` characters — is not scored at all and yields `nil`.
  """
  @spec best_match(String.t(), [String.t()], float()) :: String.t() | nil
  def best_match(term, candidates, min_score) do
    # A name that is not UTF-8 (a path segment like `/caf%E9`) has no
    # characters to compare, and no relation could be called that: no hint.
    if String.valid?(term), do: best_valid_match(term, candidates, min_score)
  end

  defp best_valid_match(term, candidates, min_score) do
    normalized = normalize(term)
    term_length = length(normalized)

    if term_length > @max_identifier_length and
         ceiling(term_length, @max_identifier_length) < min_score do
      nil
    else
      scored_match(normalized, term_length, candidates, min_score)
    end
  end

  defp scored_match(term, term_length, candidates, min_score) do
    candidates
    |> Enum.sort()
    |> Enum.flat_map(fn candidate ->
      normalized = normalize(candidate)
      score = reachable_score(term, term_length, normalized, length(normalized), min_score)

      if score >= min_score, do: [{score, candidate}], else: []
    end)
    |> case do
      [] -> nil
      scored -> scored |> Enum.max_by(&elem(&1, 0)) |> elem(1)
    end
  end

  # The pair's score, or its ceiling when that already falls short of
  # `min_score` — the caller discards it either way, and the Levenshtein
  # matrix is never built.
  defp reachable_score(left, left_length, right, right_length, min_score) do
    ceiling = ceiling(left_length, right_length)

    if ceiling < min_score do
      ceiling
    else
      score(left, left_length, right, right_length)
    end
  end

  @doc """
  Similarity of two already-normalized names in `0.0..1.0`: one minus the edit
  distance over the length of the longer name.
  """
  @spec score(String.t(), String.t()) :: float()
  def score(a, b) do
    left = String.to_charlist(a)
    right = String.to_charlist(b)

    score(left, length(left), right, length(right))
  end

  defp score(left, left_length, right, right_length) do
    longest = max(left_length, right_length)

    if longest == 0 do
      1.0
    else
      1.0 - distance(left, right) / longest
    end
  end

  # The highest score two names of these lengths can reach: the edit distance
  # is at least the difference in length. Written with the same arithmetic as
  # `score/4`, so it is an upper bound in floating point too, not just on paper.
  defp ceiling(left_length, right_length) do
    longest = max(left_length, right_length)

    if longest == 0 do
      1.0
    else
      1.0 - abs(left_length - right_length) / longest
    end
  end

  # Lowercased, as the characters `score/2` counts.
  defp normalize(name), do: name |> String.downcase() |> String.to_charlist()

  # Levenshtein distance, computed one row of the DP matrix at a time.
  defp distance(left, right) do
    first_row = Enum.to_list(0..length(right))

    left
    |> Enum.with_index(1)
    |> Enum.reduce(first_row, fn {char, row_index}, previous_row ->
      next_row(char, right, previous_row, row_index)
    end)
    |> List.last()
  end

  defp next_row(char, right, previous_row, row_index) do
    [diagonal | rest] = previous_row

    {row, _acc} =
      Enum.map_reduce(Enum.zip(right, rest), {row_index, diagonal}, fn {other, above},
                                                                       {left_cell, diagonal} ->
        cost = if char == other, do: 0, else: 1
        cell = Enum.min([left_cell + 1, above + 1, diagonal + cost])
        {cell, {cell, above}}
      end)

    [row_index | row]
  end
end
