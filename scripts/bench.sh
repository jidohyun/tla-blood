#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

export PATH="$HOME/.blood/bin:$HOME/.bun/bin:$PATH"

RUNS="${BENCH_RUNS:-3}"
TLA_TS_ONLY=0
SKIP_BUILD=0
NO_PACKED=0
AOT_MODE=0
ALL_SPECS=0

for arg in "$@"; do
  case "$arg" in
    --aot) AOT_MODE=1 ;;
    --all|--examples) ALL_SPECS=1 ;;
    --tla-ts-only) TLA_TS_ONLY=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --no-packed) NO_PACKED=1 ;;
    -h|--help)
      echo "Usage: $0 [--all|--examples] [--aot] [--tla-ts-only] [--skip-build] [--no-packed]"
      echo "Env:   BENCH_RUNS=3 (median of N runs)"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

# Resolve tla-ts command
TLA_TS_CMD=()
if [[ -f "$HOME/Developer/tla-ts/packages/tla-ts/dist/cli.js" ]] && command -v node >/dev/null 2>&1; then
  TLA_TS_CMD=(node "$HOME/Developer/tla-ts/packages/tla-ts/dist/cli.js")
  TLA_TS_LABEL="tla-ts (node dist)"
elif [[ -f "$HOME/Developer/tla-ts/packages/tla-ts/src/cli.ts" ]] && command -v bun >/dev/null 2>&1; then
  TLA_TS_CMD=(bun "$HOME/Developer/tla-ts/packages/tla-ts/src/cli.ts")
  TLA_TS_LABEL="tla-ts (bun)"
elif command -v npx >/dev/null 2>&1; then
  TLA_TS_CMD=(npx --yes tla)
  TLA_TS_LABEL="tla-ts (npx)"
else
  echo "Error: could not find tla-ts (checked ~/Developer/tla-ts and npx)." >&2
  exit 1
fi

# Resolve optional TLA-Library paths for tla-ts (TLAPS.tla, TCommit.tla, Relation.tla)
TMP_TLA_LIB=""
cleanup() {
  if [[ -n "$TMP_TLA_LIB" && -d "$TMP_TLA_LIB" ]]; then
    rm -rf "$TMP_TLA_LIB"
  fi
}
trap cleanup EXIT

TLA_LIB_DIRS=()
for lib_dir in \
  "$HOME/Developer/tla-ts/packages/tla-ts/tests/fixtures/typescript/examples/lock" \
  "$HOME/Developer/tla-ts/packages/tla-ts/tests/fixtures/typescript/examples/transaction-commit"; do
  if [[ -d "$lib_dir" ]]; then
    TLA_LIB_DIRS+=("$lib_dir")
  fi
done
if [[ "$ALL_SPECS" -eq 1 ]]; then
  TMP_TLA_LIB="$(mktemp -d)"
  cat <<'EOF' > "$TMP_TLA_LIB/Relation.tla"
---- MODULE Relation ----
IsIrreflexiveUnder(R(_, _), S) == \A x \in S : ~R(x, x)
IsAsymmetricUnder(R(_, _), S) == \A x, y \in S : R(x, y) => ~R(y, x)
IsTransitiveUnder(R(_, _), S) == \A x, y, z \in S : (R(x, y) /\ R(y, z)) => R(x, z)
IsConnectedUnder(R(_, _), S) == \A x, y \in S : (x # y) => (R(x, y) \/ R(y, x))
IsStrictlyPartiallyOrderedUnder(R(_, _), S) ==
  IsIrreflexiveUnder(R, S) /\ IsAsymmetricUnder(R, S) /\ IsTransitiveUnder(R, S)
IsStrictlyTotallyOrderedUnder(R(_, _), S) ==
  IsStrictlyPartiallyOrderedUnder(R, S) /\ IsConnectedUnder(R, S)
====
EOF
  TLA_LIB_DIRS+=("$TMP_TLA_LIB")
fi
TLA_LIB=""
if [[ "${#TLA_LIB_DIRS[@]}" -gt 0 ]]; then
  TLA_LIB="$(IFS=:; echo "${TLA_LIB_DIRS[*]}")"
fi

if [[ "$TLA_TS_ONLY" -eq 0 && "$SKIP_BUILD" -eq 0 ]]; then
  echo "Building tla-blood (--release)..." >&2
  blood build tla_blood.main -o ./tla-blood --release
fi

if [[ "$TLA_TS_ONLY" -eq 0 && ! -x "$ROOT_DIR/tla-blood" ]]; then
  echo "Error: $ROOT_DIR/tla-blood not found or not executable." >&2
  exit 1
fi

python3 - "$ROOT_DIR" "$RUNS" "$TLA_TS_ONLY" "$NO_PACKED" "$AOT_MODE" "$ALL_SPECS" "$TLA_LIB" "$TLA_TS_LABEL" "${TLA_TS_CMD[@]}" <<'PY'
import os
import re
import statistics
import subprocess
import sys
import time

root_dir = sys.argv[1]
runs = int(sys.argv[2])
tla_ts_only = sys.argv[3] == "1"
no_packed = sys.argv[4] == "1"
aot_mode = sys.argv[5] == "1"
all_specs = sys.argv[6] == "1"
tla_lib = sys.argv[7]
tla_ts_label = sys.argv[8]
tla_ts_cmd = sys.argv[9:]

# (name, spec_path, cfg_path_or_none, expected_distinct, needs_tla_lib)
benchmarks = [
    ("Queue", os.path.join(root_dir, "benchmarks/queue/Queue.tla"), None, 44044, False),
    ("Philosophers", os.path.join(root_dir, "benchmarks/philosophers/Philosophers.tla"), None, 128889, False),
    ("Commit", os.path.join(root_dir, "benchmarks/commit/Commit.tla"), None, 282251, False),
]
if all_specs:
    benchmarks.extend([
        ("FastPaxos", os.path.join(root_dir, "benchmarks/fastpaxos/FastPaxos.tla"), None, 25617, False),
        ("GameOfLife", os.path.join(root_dir, "benchmarks/gameoflife/GameOfLife.tla"), None, 65536, False),
        (
            "EWD840",
            os.path.join(root_dir, "benchmarks/ewd840/EWD840.tla"),
            os.path.join(root_dir, "benchmarks/ewd840/EWD840_N7.cfg"),
            172286,
            True,
        ),
        ("MCbtree", os.path.join(root_dir, "benchmarks/btree/MCbtree.tla"), None, 374727, True),
        ("MCBakery", os.path.join(root_dir, "benchmarks/bakery/MCBakery.tla"), None, 655200, True),
        ("MCLamportMutex", os.path.join(root_dir, "benchmarks/lamportmutex/MCLamportMutex.tla"), None, 724274, False),
        ("PaxosCommit", os.path.join(root_dir, "benchmarks/paxoscommit/PaxosCommit.tla"), None, 1321761, True),
    ])

worker_counts = [1, 4]

STATS_RE = re.compile(r"(\d+)\s+states generated,\s+(\d+)\s+distinct states found")
RSS_RE = re.compile(r"(\d+)\s+maximum resident set size")
REAL_RE = re.compile(r"(\d+(?:\.\d+)?)\s+real")
COMPILE_RE = re.compile(r"Compiled\s+.+?\s+->\s+.+?\s+in\s+(\d+)ms")


def run_once(cmd):
    t0 = time.perf_counter_ns()
    proc = subprocess.run(
        ["/usr/bin/time", "-l", *cmd],
        capture_output=True,
        text=True,
        cwd=root_dir,
    )
    t1 = time.perf_counter_ns()
    combined = proc.stdout + "\n" + proc.stderr
    if proc.returncode != 0:
        raise RuntimeError(
            f"Command failed (exit {proc.returncode}): {' '.join(cmd)}\n{combined}"
        )

    matches = STATS_RE.findall(combined)
    if not matches:
        raise RuntimeError(
            f"Could not parse state counts from output of {' '.join(cmd)}:\n{combined}"
        )
    generated = int(matches[-1][0])
    distinct = int(matches[-1][1])

    rss_match = RSS_RE.search(proc.stderr)
    if not rss_match:
        raise RuntimeError(
            f"Could not parse maximum resident set size from /usr/bin/time -l:\n{proc.stderr}"
        )
    rss_bytes = int(rss_match.group(1))
    rss_mb = rss_bytes / (1024.0 * 1024.0)

    wall_ms = (t1 - t0) / 1_000_000.0
    real_match = REAL_RE.search(proc.stderr)
    time_real_ms = float(real_match.group(1)) * 1000.0 if real_match else wall_ms

    return {
        "wall_ms": wall_ms,
        "time_real_ms": time_real_ms,
        "rss_mb": rss_mb,
        "generated": generated,
        "distinct": distinct,
    }


def measure(cmd, expected_distinct, label):
    samples = []
    for _ in range(runs):
        s = run_once(cmd)
        if s["distinct"] != expected_distinct:
            raise AssertionError(
                f"{label} distinct state mismatch: got {s['distinct']}, expected {expected_distinct}"
            )
        samples.append(s)
    med_wall = statistics.median(s["wall_ms"] for s in samples)
    med_rss = statistics.median(s["rss_mb"] for s in samples)
    return {
        "wall_ms": med_wall,
        "rss_mb": med_rss,
        "generated": samples[0]["generated"],
        "distinct": samples[0]["distinct"],
    }


aot_bins = {}
aot_compile_ms = {}
tier2_specs = []
if aot_mode and not tla_ts_only:
    tla_blood_bin = os.path.join(root_dir, "tla-blood")
    for name, spec_path, cfg_path, _, _ in benchmarks:
        out_bin = f"/tmp/tla-blood-aot-{name}"
        if os.path.exists(out_bin):
            os.remove(out_bin)
        compile_cmd = [tla_blood_bin, "-compile", out_bin]
        if cfg_path:
            compile_cmd.extend(["-config", cfg_path])
        compile_cmd.append(spec_path)
        t0 = time.perf_counter_ns()
        proc = subprocess.run(
            compile_cmd,
            capture_output=True,
            text=True,
            cwd=root_dir,
        )
        t1 = time.perf_counter_ns()
        if proc.returncode != 0:
            if "cannot be packed" in proc.stderr:
                aot_bins[name] = None
                tier2_specs.append(name)
                print(
                    f"AOT skipped for {name} (runs on Tier-2 general Val engine)",
                    file=sys.stderr,
                )
                continue
            raise RuntimeError(
                f"AOT compile failed for {name} (exit {proc.returncode}):\n{proc.stdout}\n{proc.stderr}"
            )
        m = COMPILE_RE.search(proc.stdout)
        compile_ms = float(m.group(1)) if m else (t1 - t0) / 1_000_000.0
        aot_bins[name] = out_bin
        aot_compile_ms[name] = compile_ms
        print(f"AOT compiled {name} -> {out_bin} in {compile_ms:.0f}ms", file=sys.stderr)

rows = []
for name, spec_path, cfg_path, expected, needs_tla_lib in benchmarks:
    for workers in worker_counts:
        ts_cmd = [*tla_ts_cmd]
        if needs_tla_lib and tla_lib:
            ts_cmd.extend([f"-DTLA-Library={tla_lib}", "tlc2.TLC"])
        ts_cmd.append(spec_path)
        if cfg_path:
            ts_cmd.extend(["-config", cfg_path])
        ts_cmd.extend(["-workers", str(workers)])
        ts_res = measure(ts_cmd, expected, f"{tla_ts_label} {name} (w={workers})")

        if tla_ts_only:
            rows.append((name, workers, expected, None, None, ts_res))
        else:
            bl_cmd = [os.path.join(root_dir, "tla-blood"), spec_path]
            if cfg_path:
                bl_cmd.extend(["-config", cfg_path])
            bl_cmd.extend(["-workers", str(workers)])
            if no_packed:
                bl_cmd.append("-no-packed")
            mode_label = "tla-blood (-no-packed)" if no_packed else "tla-blood"
            bl_res = measure(bl_cmd, expected, f"{mode_label} {name} (w={workers})")
            assert bl_res["distinct"] == ts_res["distinct"] == expected, (
                f"Distinct count mismatch for {name} (w={workers}): "
                f"tla-blood={bl_res['distinct']} vs tla-ts={ts_res['distinct']} vs expected={expected}"
            )
            aot_res = None
            if aot_mode and aot_bins.get(name) is not None:
                aot_cmd = [aot_bins[name], "-workers", str(workers)]
                aot_res = measure(aot_cmd, expected, f"tla-blood (AOT) {name} (w={workers})")
                assert aot_res["distinct"] == expected, (
                    f"AOT distinct count mismatch for {name} (w={workers}): "
                    f"aot={aot_res['distinct']} vs expected={expected}"
                )
            rows.append((name, workers, expected, aot_res, bl_res, ts_res))

mode_desc = "tla-blood (-no-packed)" if no_packed else "tla-blood (packed / Tier-2)"
if aot_mode and not tla_ts_only:
    compile_parts = [
        f"{name} = {aot_compile_ms[name]:.0f}ms"
        for name, _, _, _, _ in benchmarks
        if name in aot_compile_ms
    ]
    compile_summary = ", ".join(compile_parts)
    if tier2_specs:
        compile_summary += f" (Tier-2 fallback: {', '.join(tier2_specs)})"
    print(
        f"Benchmark config: median of {runs} runs, wall time + /usr/bin/time -l peak RSS, "
        f"AOT vs {mode_desc} vs {tla_ts_label}"
    )
    print(f"AOT compile times (--release --opt 3): {compile_summary}\n")
    if tier2_specs:
        print(
            "| Benchmark | Workers | Distinct States | AOT (ms) | tla-blood (ms) | tla-ts (ms) | Best vs tla-ts | AOT vs Packed | AOT RSS (MB) | tla-blood RSS (MB) | tla-ts RSS (MB) |"
        )
    else:
        print(
            "| Benchmark | Workers | Distinct States | AOT (ms) | Packed (ms) | tla-ts (ms) | AOT vs tla-ts | AOT vs Packed | AOT RSS (MB) | Packed RSS (MB) | tla-ts RSS (MB) |"
        )
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for name, workers, expected, aot_res, bl_res, ts_res in rows:
        if aot_res is not None:
            vs_ts = ts_res["wall_ms"] / aot_res["wall_ms"] if aot_res["wall_ms"] > 0 else 0.0
            vs_packed = bl_res["wall_ms"] / aot_res["wall_ms"] if aot_res["wall_ms"] > 0 else 0.0
            print(
                f"| {name} | {workers} | {expected:,} | {aot_res['wall_ms']:.1f} | {bl_res['wall_ms']:.1f} | {ts_res['wall_ms']:.1f} | {vs_ts:.2f}x | {vs_packed:.2f}x | {aot_res['rss_mb']:.1f} | {bl_res['rss_mb']:.1f} | {ts_res['rss_mb']:.1f} |"
            )
        else:
            vs_ts = ts_res["wall_ms"] / bl_res["wall_ms"] if bl_res["wall_ms"] > 0 else 0.0
            print(
                f"| {name} | {workers} | {expected:,} | Tier 2 | {bl_res['wall_ms']:.1f} | {ts_res['wall_ms']:.1f} | {vs_ts:.2f}x | - | - | {bl_res['rss_mb']:.1f} | {ts_res['rss_mb']:.1f} |"
            )
elif tla_ts_only:
    print(f"Benchmark config: median of {runs} runs, wall time + /usr/bin/time -l peak RSS, baseline = {tla_ts_label}\n")
    print("| Benchmark | Workers | Distinct States | tla-ts Wall (ms) | tla-ts RSS (MB) |")
    print("|---|---:|---:|---:|---:|")
    for name, workers, expected, _, _, ts_res in rows:
        print(
            f"| {name} | {workers} | {expected:,} | {ts_res['wall_ms']:.1f} | {ts_res['rss_mb']:.1f} |"
        )
else:
    print(f"Benchmark config: median of {runs} runs, wall time + /usr/bin/time -l peak RSS, engine = {mode_desc}, baseline = {tla_ts_label}\n")
    print(
        "| Benchmark | Workers | Distinct States | tla-blood (ms) | tla-ts (ms) | Speedup | tla-blood RSS (MB) | tla-ts RSS (MB) | RSS Ratio |"
    )
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for name, workers, expected, _, bl_res, ts_res in rows:
        speedup = ts_res["wall_ms"] / bl_res["wall_ms"] if bl_res["wall_ms"] > 0 else 0.0
        rss_ratio = ts_res["rss_mb"] / bl_res["rss_mb"] if bl_res["rss_mb"] > 0 else 0.0
        print(
            f"| {name} | {workers} | {expected:,} | {bl_res['wall_ms']:.1f} | {ts_res['wall_ms']:.1f} | {speedup:.2f}x | {bl_res['rss_mb']:.1f} | {ts_res['rss_mb']:.1f} | {rss_ratio:.2f}x |"
        )
PY
