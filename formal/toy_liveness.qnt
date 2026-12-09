// Tooling smoke test: proves that the TLC backend really checks a temporal
// property (the unfair one fails with a stuttering trace) and checks it under
// weak fairness (the fair one passes). See formal/README.md, "Tooling".
module toy_liveness {
  var x: int

  action init = x' = 0

  action increment = all { x < 3, x' = x + 1 }

  action stutter = x' = x

  action step = any { increment, stutter }

  // Fails: nothing forces `increment` to ever be taken.
  temporal reachesThree = eventually(x == 3)

  // Passes: weak fairness of `increment` forbids stuttering forever while it
  // is enabled.
  temporal fairReachesThree = weakFair(increment, x) implies eventually(x == 3)
}
