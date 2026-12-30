<p align="center">
  <img src="assets/banner.png" alt="tla-blood: native TLA+ model checker in Blood with two-tier bit-packed BFS" width="100%" />
</p>

# tla-blood

Native TLA+ model checker written in Blood (`v0.0.26`) with TLC-compatible CLI output and exit codes.

## Build and Run

Requires Blood `0.0.26` (`export PATH="$HOME/.blood/bin:$PATH"`).

```sh
blood build tla_blood.main -o ./tla-blood --release
```

Run a specification (looks for `<Spec>.cfg` next to `<Spec>.tla` when `-config` is omitted):

```sh
./tla-blood benchmarks/queue/Queue.tla
./tla-blood benchmarks/philosophers/Philosophers.tla -workers 4
./tla-blood benchmarks/commit/Commit.tla -config benchmarks/commit/Commit.cfg -workers 4
```

CLI options:

- `-config <Spec.cfg>`: explicit TLC configuration file.
- `-workers <N>`: worker thread count (default `1`).
- `-deadlock` / `-nodeadlock`: override `CHECK_DEADLOCK` from `.cfg`.
- `-no-packed`: disable the packed-state fast tier and run the general `Val` engine directly.

Exit codes match TLC:

- `0`: model checking completed with no errors.
- `11`: deadlock reached (prints shortest BFS trace).
- `12`: invariant violated (prints shortest BFS trace).
- `1`: CLI usage, I/O, parse, or evaluation error.

Run the test suite and lint checks:

```sh
blood check
blood lint
blood test --release
```

## Architecture

`tla-blood` compiles to a standalone native binary with no GC pause, no VM warmup, and no cross-thread message serialization. Execution uses a two-tier engine: a bit-packed fast tier for finite-domain specs, with automatic soundness-preserving fallback to a general `Val` interpreter.

- **Frontend (`ast.blood`, `lexer.blood`, `parser.blood`, `cfg.blood`)**: Parses TLA+ modules (indentation-sensitive `/\` and `\/` junction lists, quantifiers, records, functions, `EXCEPT`, `UNCHANGED`, `[][Next]_vars`) and TLC `.cfg` files.
- **Tier 1: Packed-state fast engine (`packed_layout.blood`, `packed_ir.blood`, `packed_compile.blood`, `packed_exec.blood`, `packed_checker.blood`)**: Infers finite variable domains from invariants, constraints, and actions, then packs each state into 1 to 8 `u64` words (`Queue` = 2 words, `Philosophers` = 3 words, `Commit` = 4 words) using scalars, 64-bit bitsets, byte-packed dense functions (8 entries per word), and bounded sequences. Compiles `Next`, `CONSTRAINT`, and `INVARIANT` expressions into a flat register IR (`PExpr` / `PAction`) with precomputed lookup tables for parameterized records and hoisted quantifiers. Executes transitions on the stack with zero heap allocations per state over flat `stride`-word frontiers, compact 12-byte `(fp, parent_id)` trace tables, and a persistent lock-free `Atomic<u64>` visited set for multi-worker BFS. Every packed write checks domain bounds at runtime; if any construct is unsupported or a write leaves the inferred domain, `check_model` transparently falls back to Tier 2 so `TypeOK` violations are never missed.
- **Tier 2: General `Val` engine (`value.blood`, `fingerprint.blood`, `state_table.blood`, `eval.blood`, `checker.blood`)**: Handles arbitrary TLA+ specifications (unbounded integers, dynamic sets, nested records and functions) and serves as the fallback target when Tier 1 returns `.None`, deopts at runtime, or is disabled with `-no-packed`. Stores `Set` and `Func` as sorted canonical arrays with native 64-bit hashing (`@overflow(wrap)`), lazy membership checks, lazy `NextSlot` pre-dedup transitions, and `std.tasks.PoolTasks` parallel BFS with parent-fingerprint trace replay.
- **CLI (`main.blood`)**: Wires `std.sys.Host` and `std.tasks.PoolTasks`, parses TLC-compatible flags, and formats pass summaries and shortest-path violation traces.

## Benchmarks

Run the head-to-head comparison harness (`./scripts/bench.sh`). It builds `./tla-blood --release`, runs 3 trials per configuration, asserts exact distinct state counts (`44,044`, `128,889`, `282,251`), and measures median wall time and `/usr/bin/time -l` peak RSS:

```sh
./scripts/bench.sh
```

Measured on Apple M5 (10 cores, macOS 27.3), Blood `0.0.26`, baseline `tla-ts` on Bun `1.4.5` (median of 3 runs):

| Benchmark | Workers | Distinct States | tla-blood (ms) | tla-ts (ms) | Speedup | tla-blood RSS (MB) | tla-ts RSS (MB) | RSS Ratio |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Queue | 1 | 44,044 | 11.2 | 102.7 | 9.15x | 5.4 | 111.4 | 20.61x |
| Queue | 4 | 44,044 | 7.2 | 103.8 | 14.37x | 7.7 | 111.6 | 14.43x |
| Philosophers | 1 | 128,889 | 82.1 | 133.5 | 1.63x | 9.0 | 103.7 | 11.46x |
| Philosophers | 4 | 128,889 | 28.7 | 134.6 | 4.69x | 10.3 | 106.4 | 10.29x |
| Commit | 1 | 282,251 | 148.8 | 175.4 | 1.18x | 22.0 | 114.1 | 5.20x |
| Commit | 4 | 282,251 | 45.3 | 174.5 | 3.85x | 22.7 | 114.2 | 5.03x |

`tla-blood` beats `tla-ts` on all three benchmarks at both 1 worker (1.18x to 9.15x faster) and 4 workers (3.85x to 14.37x faster). Peak RSS stays between 5.4 MB and 22.7 MB across all runs, using 5.0x to 20.6x less memory than `tla-ts`. Parallel BFS scales 2.86x on `Philosophers` and 3.28x on `Commit` from 1 to 4 workers.

## License

MIT. See [LICENSE](LICENSE).

The three benchmark specifications under `benchmarks/` (`Queue`, `Philosophers`, `Commit`) are taken from [aidenybai/tla-ts](https://github.com/aidenybai/tla-ts) for apples-to-apples comparison.

