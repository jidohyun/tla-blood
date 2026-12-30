<p align="center">
  <img src="assets/banner.png" alt="tla-blood: native TLA+ model checker in Blood with two-tier bit-packed BFS" width="100%" />
</p>

# tla-blood

Native TLA+ model checker written in Blood (`v0.0.26`) with TLC-compatible CLI output, multi-module `EXTENDS` loading, AOT compilation, and NDJSON trace validation.

## Build and Run

Requires Blood `0.0.26` (`export PATH="$HOME/.blood/bin:$PATH"`).

```sh
blood build tla_blood.main -o ./tla-blood --release
```

Run a specification (looks for `<Spec>.cfg` next to `<Spec>.tla` when `-config` is omitted, and resolves sibling `EXTENDS` modules such as `MCBakery` -> `Bakery` automatically):

```sh
./tla-blood benchmarks/queue/Queue.tla
./tla-blood benchmarks/philosophers/Philosophers.tla -workers 4
./tla-blood benchmarks/commit/Commit.tla -config benchmarks/commit/Commit.cfg -workers 4
./tla-blood benchmarks/ewd840/EWD840.tla -config benchmarks/ewd840/EWD840_N7.cfg -workers 4
./tla-blood benchmarks/bakery/MCBakery.tla -workers 4
./tla-blood benchmarks/paxoscommit/PaxosCommit.tla -workers 4
```

CLI options:

- `-config <Spec.cfg>`: explicit TLC configuration file.
- `-workers <N>`: worker thread count (default `1`).
- `-deadlock` / `-nodeadlock`: override `CHECK_DEADLOCK` from `.cfg`.
- `-no-packed`: disable the packed-state fast tier and run the general `Val` engine directly.
- `-emit-blood <path|->`: emit a standalone native Blood checker for the specification (use `-` to print to stdout).
- `-compile <out_bin>`: AOT-compile the specification into a standalone native executable (`blood build --release --opt 3`).
- `-trace <trace.ndjson>`: validate an NDJSON state trace against the specification.

When a `.cfg` declares temporal `PROPERTIES` (such as `benchmarks/ewd840/EWD840.cfg`), `tla-blood` prints a stderr notice that temporal properties are not yet checked and verifies safety `INVARIANTS` only.

### AOT Native Compilation (`-compile` / `-emit-blood`)

Compile any finite-domain specification (including multi-module `EXTENDS` specs) into a specialized native binary with zero interpreter dispatch:

```sh
# Emit readable standalone Blood source
./tla-blood -emit-blood QueueChecker.blood benchmarks/queue/Queue.tla

# Compile directly to a standalone native executable
./tla-blood -compile /tmp/bakery-checker benchmarks/bakery/MCBakery.tla
/tmp/bakery-checker -workers 4
```

Compiled binaries accept `-workers <N>`, `-deadlock`, and `-nodeadlock`, print TLC-compatible violation traces, and exit `2` if a state leaves the inferred finite domain at runtime.

### Production Trace Validation (`-trace`)

Validate real NDJSON state logs (one JSON object per step) from live services or test suites against a TLA+ spec:

```sh
cat <<'EOF' > /tmp/queue.ndjson
{"queue": [], "received": []}
{"queue": ["a"], "received": []}
{"queue": ["a", "b"], "received": []}
{"queue": ["b"], "received": ["a"]}
{"queue": ["b"], "received": ["a"]}
EOF

./tla-blood benchmarks/queue/Queue.tla -trace /tmp/queue.ndjson
```

Trace validation checks step 1 against `Init`, every subsequent step against `[Next]_vars` (allowing stuttering steps), and every step against `CONSTRAINT` and `INVARIANT` predicates. It infers `ModelVal`, `Set`, `Seq`, record, and function shapes from the specification and supports explicit `{"$model": "a"}`, `{"$set": [...]}`, and `{"$str": "..."}` overrides.

Exit codes match TLC (plus `13` for trace step failures):

- `0`: model checking or trace validation completed with no errors.
- `11`: deadlock reached (prints shortest BFS trace).
- `12`: invariant violated (prints shortest BFS trace or failing trace step).
- `13`: trace validation failure (`Init` mismatch, illegal transition, or violated `CONSTRAINT`).
- `1`: CLI usage, I/O, parse, or evaluation error.

Run the test suite and lint checks:

```sh
blood check
blood lint
blood test --all-reaching --release
```

## Architecture

`tla-blood` compiles to a standalone native binary with no GC pause, no VM warmup, and no cross-thread message serialization. Execution spans five components:

- **Frontend and Module Loader (`ast.blood`, `lexer.blood`, `parser.blood`, `cfg.blood`, `loader.blood`)**: Parses TLA+ modules (indentation-sensitive `/\` and `\/` junction lists, quantifiers with tuple destructuring, `CASE`, `\X`, recursive operators and functions, user-defined infix operators, records, functions, chained `EXCEPT`, `UNCHANGED`, `[][Next]_vars`, `ASSUME`, `INSTANCE`, and TLAPS proof skipping) and TLC `.cfg` files (including operator overrides such as `Nat <- NatOverride`, nested sets, and `PROPERTIES`). `loader.blood` recursively loads sibling `EXTENDS` modules in dependency order across all CLI modes.
- **AOT Native Codegen (`aot_codegen.blood`)**: Lowers any `PackedProgram` into a standalone `namespace tla_spec` Blood program with exact-width `State` structs (`w0..w{k-1}`), inline `mix64` fingerprinting, compile-time lookup tables, straight-line transition/invariant code, compact `for`-loop initial state generators, runtime bounds/deopt guards, and single- or multi-worker BFS. Invoked via `-emit-blood` or `-compile`.
- **Tier 1: Packed-state fast engine (`packed_layout.blood`, `packed_ir.blood`, `packed_compile.blood`, `packed_exec.blood`, `packed_checker.blood`)**: Infers finite variable domains from invariants, constraints, and actions, then packs each state into 1 to 8 `u64` words (`Queue` = 2 words, `GameOfLife` = 2 words, `Philosophers` = 3 words, `Commit` = 4 words, `EWD840` = 4 words, `MCBakery` = 6 words) using scalars, 64-bit bitsets, byte-packed dense functions (including 1-byte bitmasks for `SUBSET` codomains), and bounded sequences. Compiles `Next`, `CONSTRAINT`, and `INVARIANT` expressions into a flat register IR (`PExpr` / `PAction`) with precomputed lookup tables and stack-allocated transitions over flat `stride`-word frontiers and a lock-free `Atomic<u64>` visited set. Every packed write checks domain bounds at runtime; if any construct is unsupported or a write leaves the inferred domain, `check_model` falls back to Tier 2 so `TypeOK` violations are never missed.
- **Tier 2: General `Val` engine (`value.blood`, `fingerprint.blood`, `state_table.blood`, `eval.blood`, `checker.blood`)**: Handles arbitrary TLA+ specifications (unbounded integers, dynamic nested sets/records/functions such as `PaxosCommit`, lazy recursive `LET` functions over `SUBSET S`, and config operator overrides) and serves as the fallback target when Tier 1 returns `.None`, deopts at runtime, or is disabled with `-no-packed`. Stores `Set` and `Func` as sorted canonical arrays with native 64-bit hashing (`@overflow(wrap)`), lazy membership checks, lazy `NextSlot` pre-dedup transitions, and `std.tasks.PoolTasks` parallel BFS with parent-fingerprint trace replay.
- **Trace Validator (`trace_validate.blood`) and CLI (`main.blood`)**: Decodes NDJSON state streams into canonical `Val` states using schema inference from `Init` and `TypeOK`, wires `std.sys.Host` and `std.tasks.PoolTasks`, parses TLC-compatible flags plus `-emit-blood`, `-compile`, and `-trace`, prints safety-only notices when `.cfg` includes `PROPERTIES`, and formats pass summaries and shortest-path violation traces.

## Benchmarks

Run the head-to-head comparison harness (`./scripts/bench.sh`). The default mode benchmarks the 3 core specs (`Queue`, `Philosophers`, `Commit`). Pass `--all` (or `--examples`) to benchmark all 7 specs, and `--aot` to pre-compile every packable spec once with `-compile` while running Tier-2 specs (`PaxosCommit`) directly through `./tla-blood`. Every run asserts exact distinct state count parity against `tla-ts` and records median wall time and `/usr/bin/time -l` peak RSS across 3 runs:

```sh
./scripts/bench.sh --aot
./scripts/bench.sh --all --aot
```

Measured on Apple M5 (10 cores, macOS 27.3), Blood `0.0.26`, baseline `tla-ts` on Bun `1.4.5` (median of 3 runs). `EWD840` uses `benchmarks/ewd840/EWD840_N7.cfg` (`N = 7`, 172,286 states); upstream `EWD840.cfg` (`N = 3`, 302 states) also passes with the `PROPERTIES` notice.

AOT compile times (`--release --opt 3`): `Queue` = 689 ms, `Philosophers` = 536 ms, `Commit` = 565 ms, `GameOfLife` = 581 ms, `EWD840` = 904 ms, `MCBakery` = 1,194 ms (`PaxosCommit` runs on Tier 2).

| Benchmark | Workers | Distinct States | AOT (ms) | tla-blood (ms) | tla-ts (ms) | Best vs tla-ts | AOT vs Packed | AOT RSS (MB) | tla-blood RSS (MB) | tla-ts RSS (MB) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Queue | 1 | 44,044 | 5.7 | 9.2 | 120.9 | 21.28x | 1.62x | 4.9 | 5.8 | 115.8 |
| Queue | 4 | 44,044 | 4.8 | 6.8 | 106.6 | 22.16x | 1.41x | 7.2 | 8.3 | 112.2 |
| Philosophers | 1 | 128,889 | 34.6 | 86.2 | 138.8 | 4.01x | 2.49x | 8.4 | 9.5 | 103.9 |
| Philosophers | 4 | 128,889 | 11.9 | 30.1 | 139.1 | 11.65x | 2.52x | 10.1 | 11.1 | 103.8 |
| Commit | 1 | 282,251 | 79.5 | 152.6 | 183.1 | 2.30x | 1.92x | 21.5 | 22.4 | 113.4 |
| Commit | 4 | 282,251 | 26.5 | 63.6 | 238.7 | 9.02x | 2.40x | 22.5 | 24.6 | 113.2 |
| GameOfLife | 1 | 65,536 | 15.0 | 74.4 | 482.8 | 32.19x | 4.96x | 6.2 | 12.5 | 159.0 |
| GameOfLife | 4 | 65,536 | 6.9 | 28.1 | 451.6 | 65.44x | 4.08x | 10.5 | 16.9 | 160.6 |
| EWD840 | 1 | 172,286 | 76.7 | 248.3 | 211.8 | 2.76x | 3.24x | 20.5 | 22.8 | 143.4 |
| EWD840 | 4 | 172,286 | 29.4 | 73.6 | 218.2 | 7.41x | 2.50x | 26.6 | 29.2 | 150.2 |
| MCBakery | 1 | 655,200 | 111.2 | 827.3 | 717.1 | 6.45x | 7.44x | 133.3 | 111.7 | 242.5 |
| MCBakery | 4 | 655,200 | 58.4 | 629.4 | 699.1 | 11.96x | 10.77x | 165.7 | 144.2 | 239.8 |
| PaxosCommit | 1 | 1,321,761 | Tier 2 | 74,029.4 | 7,208.2 | 0.10x | - | - | 5,260.4 | 339.8 |
| PaxosCommit | 4 | 1,321,761 | Tier 2 | 27,239.3 | 8,141.0 | 0.30x | - | - | 5,636.5 | 328.8 |

Across the 6 packed/AOT benchmarks (up to 655,200 distinct states), AOT binaries finish in 4.8 ms to 58.4 ms at 4 workers, running 7.41x to 65.44x faster than `tla-ts` (`GameOfLife` 65.44x, `Queue` 22.16x, `MCBakery` 11.96x, `Philosophers` 11.65x, `Commit` 9.02x, `EWD840` 7.41x) with 1.4x to 23.6x lower peak RSS. `PaxosCommit` (1,321,761 distinct states, dynamic nested record sets and recursive `LET` functions) runs on the Tier-2 general `Val` engine with exact state count parity against `tla-ts`.

## License

MIT. See [LICENSE](LICENSE).

Benchmark specification sources:

- `benchmarks/{queue,philosophers,commit}` (`Queue`, `Philosophers`, `Commit`) are taken from [aidenybai/tla-ts](https://github.com/aidenybai/tla-ts) for head-to-head comparison.
- `benchmarks/{gameoflife,ewd840,bakery,paxoscommit}` (`GameOfLife`, `EWD840`, `MCBakery` / `Bakery`, `PaxosCommit`) are taken from [tlaplus/Examples](https://github.com/tlaplus/Examples) (commit `59fd4c8`, MIT License).
