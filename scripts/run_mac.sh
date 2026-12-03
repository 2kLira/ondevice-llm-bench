#!/usr/bin/env bash
# Runs the whole Mac benchmark and regenerates every derived file.
#
#   scripts/run_mac.sh            full run (several hours; prints an estimate first)
#   scripts/run_mac.sh --smoke    end-to-end check on one small model (about 30 minutes),
#                                 writes to results/smoke/
#                                 and is never used by the report
#   SEED=1234 scripts/run_mac.sh  reuse a schedule seed (default: random, recorded)
#   SUITES="burst sustained" scripts/run_mac.sh   run a subset
#
# Needs: Apple Silicon Mac on AC power, Low Power Mode off, Xcode with Swift
# 6.3+, Python 3.11+ with analysis/requirements.txt, and sudo for powermetrics.
set -euo pipefail

cd "$(dirname "$0")/.."
REPO=$(pwd)

MODE=full
[[ "${1:-}" == "--smoke" ]] && MODE=smoke
SUITES=${SUITES:-"selfcheck burst library_check sustained quality"}

if [[ $MODE == smoke ]]; then
  CONFIG=config/smoke.json
  OUT_ROOT=results/smoke
  TASKS=results/smoke/tasks-smoke.jsonl   # 20 tasks: a smoke run checks the pipeline, not quality
  mkdir -p results/smoke && head -n 20 quality/tasks.jsonl > "$TASKS"
else
  CONFIG=config/bench.json
  OUT_ROOT=results/raw
  TASKS=quality/tasks.jsonl
fi

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

# ------------------------------------------------------------------ preflight
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || die "needs an Apple Silicon Mac"
pmset -g batt | head -1 | grep -q "AC Power" || die "plug the Mac in: battery power changes clocks"
# Low Power Mode is "lowpowermode 1" on most Macs and "powermode 1" on Macs
# that also offer High Power Mode; either way it changes clocks.
if pmset -g | grep -Eq "^[[:space:]]*(lowpowermode|powermode)[[:space:]]+1"; then die "turn Low Power Mode off"; fi
command -v xcodebuild >/dev/null || die "Xcode not found"
python3 -c "import numpy, pandas, scipy, matplotlib" 2>/dev/null \
  || die "pip install -r analysis/requirements.txt"
[[ -f Package.resolved ]] || die "run 'swift package resolve' and commit Package.resolved first"

python3 scripts/gen_buildinfo.py --out results/buildinfo.json
SEED=${SEED:-$(python3 -c "import secrets; print(secrets.randbelow(2**53))")}
MODEL=$(sysctl -n hw.model)
ENV_ID="mac-${MODEL}-$(date -u +%Y%m%dT%H%M%SZ)"
OUT="$OUT_ROOT/$ENV_ID"
STATE=results/.state
mkdir -p "$OUT" "$STATE"
say "env $ENV_ID, seed $SEED, writing to $OUT"

# ------------------------------------------------------------------ build
# xcodebuild (not swift build) so the Metal shaders are compiled into the
# mlx-swift bundle next to the binary.
say "building bench (Release)"
xcodebuild build -scheme bench -configuration Release -destination "platform=macOS,arch=arm64" \
  -derivedDataPath .build/xcode -onlyUsePackageVersionsFromResolvedFile \
  -skipPackagePluginValidation -skipMacroValidation -quiet
BENCH=.build/xcode/Build/Products/Release/bench
[[ -x $BENCH ]] || die "build did not produce $BENCH"

COMMON=(--config "$CONFIG" --prompts prompts/conversation.json --buildinfo results/buildinfo.json
        --state "$STATE" --seed "$SEED" --env-id "$ENV_ID")

say "fetching pinned model snapshots (only downloads what is missing)"
"$BENCH" download --config "$CONFIG" --state "$STATE"

# Keep the Mac awake and the display on for the whole run.
caffeinate -dimsu -w $$ &

# ------------------------------------------------------------------ power capture
POWER_PID=""
start_power() {  # $1 = name
  rm -f "$OUT/.stop-power"
  sudo -v
  # -n: never prompt from the background; no terminal I/O at all (a
  # background job touching the terminal gets stopped by SIGTTOU).
  sudo -n python3 scripts/power_capture.py --out "$OUT/powermetrics-$1" --stop-file "$OUT/.stop-power" \
    </dev/null >"$OUT/power_capture.log" 2>&1 &
  POWER_PID=$!
  sleep 2
}
stop_power() {
  if [[ -n $POWER_PID ]]; then
    touch "$OUT/.stop-power"
    wait "$POWER_PID" 2>/dev/null || true
    rm -f "$OUT/.stop-power"
    POWER_PID=""
  fi
}
trap stop_power EXIT

FAILURES=()
run_blocks() {  # $1 = suite
  local suite=$1
  local n
  n=$("$BENCH" plan --suite "$suite" --seed "$SEED" --config "$CONFIG" | wc -l | tr -d ' ')
  say "$suite: $n blocks, one process each"
  for ((i = 0; i < n; i++)); do
    # A process that dies is recorded as "killed" by the next one; failures
    # are data, so the run continues and they are listed at the end.
    "$BENCH" run-block --suite "$suite" --index "$i" --out "$OUT/$suite.jsonl" "${COMMON[@]}" \
      || FAILURES+=("$suite block $i (exit $?)")
  done
}

# ------------------------------------------------------------------ estimate
python3 - "$CONFIG" <<'EOF'
import json, sys
c = json.load(open(sys.argv[1]))
b, s = c["burst"], c["sustained"]
m = sum(x["enabled"] for x in c["models"])
blocks = m * b["pairs_per_model"] * 2
runs = blocks * (max(b["warmup_runs"], len(b["prompt_targets"])) + len(b["prompt_targets"]) * b["runs_per_block_per_length"])
overhead = blocks * (b["cooldown_s"] + b["idle_baseline_s"]) / 3600
sustained = m * 2 * s["reps"] * (s["duration_s"] + b["cooldown_s"]) / 3600
print(f"==> estimate: burst {blocks} blocks / {runs} runs (cooldowns alone {overhead:.1f} h), sustained {sustained:.1f} h")
EOF

for suite in $SUITES; do
  case $suite in
    selfcheck|library_check)
      run_blocks "$suite" ;;
    burst)
      start_power burst
      run_blocks burst
      stop_power ;;
    sustained)
      "$BENCH" sustained --out "$OUT/sustained.jsonl" "${COMMON[@]}" || FAILURES+=("sustained (exit $?)") ;;
    quality)
      "$BENCH" quality --tasks "$TASKS" --out "$OUT/quality.jsonl" "${COMMON[@]}" || FAILURES+=("quality (exit $?)") ;;
    *) die "unknown suite $suite" ;;
  esac
done

# One last process so that a death in the final block is recorded too.
"$BENCH" recover --out "$OUT/recovered.jsonl" "${COMMON[@]}"

if ((${#FAILURES[@]})); then
  say "processes that exited with an error (their records say why):"
  printf '    %s\n' "${FAILURES[@]}"
fi

if [[ $MODE == smoke ]]; then
  say "smoke run finished: $OUT (not used by the report)"
  PYTHONPATH=analysis python3 -m benchkit check "$OUT"
  exit $?
fi

say "regenerating CSV, report, charts and README numbers"
PYTHONPATH=analysis python3 -m benchkit --results results all
say "done. Review the diff in README.md and results/ before committing."
