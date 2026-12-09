# Formal model of the WAL change feed

Work in progress; see `docs/superpowers/plans/2026-12-08-quint-wal-feed-model.md`.

## Tooling

Liveness route: `tlc-backend` — `npx quint verify toy_liveness.qnt --temporal=fairReachesThree --backend=tlc`
passes, and `--temporal=reachesThree` (no fairness) fails with a stuttering
counterexample (Quint 0.35.0, Temurin 21.0.13.1, TLC fetched by Quint on first use).
