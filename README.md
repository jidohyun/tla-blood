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
- `-emit-blood <path|->`: emit a standalone native Blood checker for the specification (use `-` to print to stdout).
- `-compile <out_bin>`: AOT-compile the specification into a standalone native executable (`blood build --release --opt 3`).
- `-trace <trace.ndjson>`: validate an NDJSON state trace against the specification.

### AOT Native Compilation (`-compile` / `-emit-blood`)

Compile any finite-domain specification into a specialized native binary with zero interpreter dispatch:

```sh
# Emit readable standalone Blood source
./tla-blood -emit-blood QueueChecker.blood benchmarks/queue/Queue.tla

# Compile directly to a standalone native executable
./tla-blood -compile /tmp/commit-checker benchmarks/commit/Commit.tla
/tmp/commit-checker -workers 4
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

`tla-blood` compiles to a standalone native binary with no GC pause, no VM warmup, and no cross-thread message serialization. Execution spans three layers:

- **Frontend (`ast.blood`, `lexer.blood`, `parser.blood`, `cfg.blood`)**: Parses TLA+ modules (indentation-sensitive `/\` and `\/` junction lists, quantifiers, records, functions, `EXCEPT`, `UNCHANGED`, `[][Next]_vars`) and TLC `.cfg` files.
- **AOT Native Codegen (`aot_codegen.blood`)**: Lowers any `PackedProgram` into a standalone `namespace tla_spec` Blood program with exact-width `State` structs (`w0..w{k-1}`), inline `mix64` fingerprinting, compile-time lookup tables, straight-line transition/invariant code, runtime bounds/deopt guards, and single- or multi-worker BFS. Invoked via `-emit-blood` or `-compile`.
- **Tier 1: Packed-state fast engine (`packed_layout.blood`, `packed_ir.blood`, `packed_compile.blood`, `packed_exec.blood`, `packed_checker.blood`)**: Infers finite variable domains from invariants, constraints, and actions, then packs each state into 1 to 8 `u64` words (`Queue` = 2 words, `Philosophers` = 3 words, `Commit` = 4 words) using scalars, 64-bit bitsets, byte-packed dense functions (8 entries per word), and bounded sequences. Compiles `Next`, `CONSTRAINT`, and `INVARIANT` expressions into a flat register IR (`PExpr` / `PAction`) with precomputed lookup tables for parameterized records and hoisted quantifiers. Executes transitions on the stack with zero heap allocations per state over flat `stride`-word frontiers, compact 12-byte `(fp, parent_id)` trace tables, and a persistent lock-free `Atomic<u64>` visited set for multi-worker BFS. Every packed write checks domain bounds at runtime; if any construct is unsupported or a write leaves the inferred domain, `check_model` transparently falls back to Tier 2 so `TypeOK` violations are never missed.
- **Tier 2: General `Val` engine (`value.blood`, `fingerprint.blood`, `state_table.blood`, `eval.blood`, `checker.blood`)**: Handles arbitrary TLA+ specifications (unbounded integers, dynamic sets, nested records and functions) and serves as the fallback target when Tier 1 returns `.None`, deopts at runtime, or is disabled with `-no-packed`. Stores `Set` and `Func` as sorted canonical arrays with native 64-bit hashing (`@overflow(wrap)`), lazy membership checks, lazy `NextSlot` pre-dedup transitions, and `std.tasks.PoolTasks` parallel BFS with parent-fingerprint trace replay.
- **Trace Validator (`trace_validate.blood`)**: Decodes NDJSON state streams into canonical `Val` states using schema inference from `Init` and `TypeOK` and verifies every step against `Init`, `[Next]_vars`, `CONSTRAINT`, and `INVARIANT`.
- **CLI (`main.blood`)**: Wires `std.sys.Host` and `std.tasks.PoolTasks`, parses TLC-compatible flags plus `-emit-blood`, `-compile`, and `-trace`, and formats pass summaries and shortest-path violation traces.

## Benchmarks

Run the head-to-head comparison harness (`./scripts/bench.sh`). Passing `--aot` pre-compiles each spec once with `-compile` and benchmarks the AOT native binary alongside the packed engine and `tla-ts`, asserting exact distinct state counts (`44,044`, `128,889`, `282,251`) and measuring median wall time and `/usr/bin/time -l` peak RSS across 3 runs:

```sh
./scripts/bench.sh --aot
```

Measured on Apple M5 (10 cores, macOS 27.3), Blood `0.0.26`, baseline `tla-ts` on Bun `1.4.5` (median of 3 runs). AOT compile times (`--release --opt 3`): `Queue` = 608 ms, `Philosophers` = 637 ms, `Commit` = 666 ms.

| Benchmark | Workers | Distinct States | AOT (ms) | Packed (ms) | tla-ts (ms) | AOT vs tla-ts | AOT vs Packed | AOT RSS (MB) | Packed RSS (MB) | tla-ts RSS (MB) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Queue | 1 | 44,044 | 10.4 | 12.4 | 149.0 | 14.27x | 1.19x | 4.9 | 5.7 | 115.8 |
| Queue | 4 | 44,044 | 5.4 | 7.1 | 114.8 | 21.27x | 1.32x | 7.1 | 8.3 | 112.5 |
| Philosophers | 1 | 128,889 | 19.8 | 85.3 | 145.7 | 7.36x | 4.31x | 8.4 | 9.4 | 106.3 |
| Philosophers | 4 | 128,889 | 11.0 | 31.6 | 141.7 | 12.93x | 2.89x | 10.1 | 11.0 | 104.2 |
| Commit | 1 | 282,251 | 52.3 | 153.8 | 179.5 | 3.43x | 2.94x | 21.3 | 22.3 | 112.3 |
| Commit | 4 | 282,251 | 19.4 | 48.1 | 179.9 | 9.25x | 2.48x | 21.8 | 23.8 | 113.8 |

AOT compilation runs `Commit` (282,251 distinct states, 2.30M transitions) in 19.4 ms at 4 workers (9.25x faster than `tla-ts`, 2.48x faster than the packed interpreter) and `Philosophers` in 11.0 ms (12.93x faster than `tla-ts`). Peak RSS stays between 4.9 MB and 21.8 MB across all runs, using 5.2x to 23.6x less memory than `tla-ts`.

## License

MIT. See [LICENSE](LICENSE).

The three benchmark specifications under `benchmarks/` (`Queue`, `Philosophers`, `Commit`) are taken from [aidenybai/tla-ts](https://github.com/aidenybai/tla-ts) for apples-to-apples comparison.

