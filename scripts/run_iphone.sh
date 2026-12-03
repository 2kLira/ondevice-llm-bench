#!/usr/bin/env bash
# Builds the iPhone harness app, runs the suites on a connected iPhone and
# copies the raw results into results/raw/<env-id>/.
#
#   DEVICE="Guillermo's iPhone" TEAM=ABCDE12345 scripts/run_iphone.sh
#   SUITES="selfcheck burst" ... scripts/run_iphone.sh     (default: selfcheck burst library_check sustained)
#
# DEVICE: name or identifier from `xcrun devicectl list devices`.
# TEAM:   your Apple Developer team id (Xcode > Settings > Accounts).
#
# The phone must stay reachable by devicectl for polling, so use airplane
# mode with Wi-Fi turned back on, and do NOT charge it during measured
# suites. If you prefer, run the suites from the app's buttons and copy
# Documents/results/ from Finder; the analysis does not care which way.
set -euo pipefail

cd "$(dirname "$0")/.."
: "${DEVICE:?set DEVICE (xcrun devicectl list devices)}"
: "${TEAM:?set TEAM (your Apple Developer team id)}"
SUITES=${SUITES:-"selfcheck burst library_check sustained"}
BUNDLE=dev.ondevicellmbench.BenchApp
POLL_S=60

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

command -v xcodegen >/dev/null || die "brew install xcodegen"
[[ -f Package.resolved ]] || die "run 'swift package resolve' and commit Package.resolved first"

SEED=${SEED:-$(python3 -c "import secrets; print(secrets.randbelow(2**53))")}

say "generating Xcode project and building (Release)"
(cd apps/BenchApp && xcodegen generate --quiet)
# The app project must resolve exactly the dependency versions the Mac uses.
PROJ_RESOLVED=apps/BenchApp/BenchApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
mkdir -p "$(dirname "$PROJ_RESOLVED")" && cp Package.resolved "$PROJ_RESOLVED"
# After xcodegen (whose outputs are git-ignored), so the dirty flag reflects
# only real changes.
python3 scripts/gen_buildinfo.py --out results/buildinfo.json
BUILD=.build/iphone
xcodebuild build -project apps/BenchApp/BenchApp.xcodeproj -scheme BenchApp -configuration Release \
  -destination "generic/platform=iOS" -derivedDataPath "$BUILD" -allowProvisioningUpdates \
  -onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation -skipMacroValidation \
  BENCH_TEAM_ID="$TEAM" -quiet
APP="$BUILD/Build/Products/Release-iphoneos/BenchApp.app"
[[ -d $APP ]] || die "build did not produce $APP"

say "installing on $DEVICE"
xcrun devicectl device install app --device "$DEVICE" "$APP" >/dev/null

INFO_JSON=$(mktemp)
xcrun devicectl device info details --device "$DEVICE" --quiet --json-output "$INFO_JSON" >/dev/null 2>&1 || true
MODEL=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1]))['result']; print(d['hardwareProperties']['productType'])" \
  "$INFO_JSON" 2>/dev/null || echo iphone)
rm -f "$INFO_JSON"
ENV_ID="iphone-${MODEL}-$(date -u +%Y%m%dT%H%M%SZ)"
OUT=results/raw/$ENV_ID
mkdir -p "$OUT"
say "env $ENV_ID, seed $SEED"

copy_from() {  # $1 = path inside the app's container, $2 = local destination
  xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --user mobile --source "$1" --destination "$2" >/dev/null 2>&1
}

launch() {  # $1 = suite
  local vars
  vars=$(printf '{"BENCH_SUITE":"%s","BENCH_SEED":"%s","BENCH_ENV_ID":"%s"}' "$1" "$SEED" "$ENV_ID")
  xcrun devicectl device process launch --device "$DEVICE" --terminate-existing \
    --environment-variables "$vars" "$BUNDLE" >/dev/null
}

# Returns 0 when the suite is done, 1 if it failed with an error, 2 if the
# app stopped sending heartbeats (killed, or suspended because the screen
# locked), 3 if the phone has been unreachable for UNREACHABLE_MAX_S.
UNREACHABLE_MAX_S=1800
wait_for() {  # $1 = suite; polls Documents/status.txt
  local tmp status beat last_seen
  tmp=$(mktemp)
  last_seen=$(date +%s)
  while true; do
    sleep "$POLL_S"
    if copy_from Documents/status.txt "$tmp"; then
      last_seen=$(date +%s)
      status=$(cat "$tmp")
      case $status in
        "done $1") rm -f "$tmp"; return 0 ;;
        failed*) rm -f "$tmp"; echo "   $status"; return 1 ;;
        "running $1 "*)
          beat=${status##* }
          if (( $(date +%s) - ${beat%.*} > 300 )); then rm -f "$tmp"; return 2; fi
          echo "   $(date +%H:%M) $status" ;;
        *) echo "   $(date +%H:%M) unexpected status: $status"; rm -f "$tmp"; return 1 ;;
      esac
    else
      echo "   $(date +%H:%M) phone not reachable, will retry"
      if (( $(date +%s) - last_seen > UNREACHABLE_MAX_S )); then rm -f "$tmp"; return 3; fi
    fi
  done
}

say "downloading model snapshots on the phone (needs network)"
launch download
wait_for download || die "download failed"

echo
echo "Now: airplane mode ON, then Wi-Fi back ON; unplug the charger; Low Power Mode OFF;"
echo "fixed brightness; keep the app in front. Press Enter to start the measured suites."
read -r

for suite in $SUITES; do
  say "$suite"
  launch "$suite"
  # A suite that dies (jetsam) leaves status "running"; relaunching resumes
  # after the last finished block and records the kill as an oom.
  fetch() { copy_from "Documents/results/$ENV_ID/$suite.jsonl" "$OUT/$suite.jsonl"; }
  relaunches=0
  while true; do
    rc=0
    wait_for "$suite" || rc=$?
    case $rc in
      0) break ;;
      1) fetch || true; die "$suite failed; partial results copied; see the app's log" ;;
      2)
        # Each relaunch records the dead block or session as "killed" and
        # skips every variant killed so far in this env, so each variant can
        # kill the app at most once per suite.
        relaunches=$((relaunches + 1))
        ((relaunches <= 10)) || { fetch || true; die "$suite: app died $relaunches times; partial results copied"; }
        say "no heartbeat for 5 minutes: app was killed or suspended; relaunching $suite (it resumes)"
        launch "$suite" ;;
      3) die "phone unreachable for $((UNREACHABLE_MAX_S / 60)) minutes; rerun to resume this env" ;;
    esac
  done
  fetch || die "could not copy $suite results"
done

say "results in $OUT"
say "regenerate everything with: PYTHONPATH=analysis python3 -m benchkit --results results all"
