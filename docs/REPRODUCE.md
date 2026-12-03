# Reproducing the results

Everything in `results/` and in the README's results block is regenerated from raw files by scripts. This page is the checklist to produce those raw files on your own devices.

## Requirements

* An Apple Silicon Mac with Xcode that ships Swift 6.3 or newer (mlx-swift 0.33.0 requires it). Since Xcode 26 the Metal toolchain is a separate component: `xcodebuild -downloadComponent MetalToolchain`.
* Python 3.11+ and `pip install -r analysis/requirements.txt`.
* For the iPhone: an Apple Developer team, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), and the phone paired with the Mac (Wi-Fi pairing works too).
* About 20 GB of free disk for the eight model snapshots.

## One-time setup

```bash
git clone https://github.com/2kLira/ondevice-llm-bench && cd ondevice-llm-bench
swift package resolve        # creates Package.resolved
git add Package.resolved && git commit -m "Pin dependency commits"
make test
```

`Package.resolved` must be committed: every build uses exactly the dependency commits it lists (`-onlyUsePackageVersionsFromResolvedFile`), and its versions are written into every result row. The scripts stop if it is missing.

Optionally, give your devices readable names in `config/device_names.json`, under `names`: `{"names": {"Mac17,2": "MacBook Pro M5 24 GB"}}`. Rows always keep the raw identifier.

## Smoke test first

```bash
make smoke
```

Runs every suite on Gemma 3 1B with tiny repetition counts and writes to `results/smoke/`, which the report never reads. It ends with `benchkit check`, which fails if any block, run or session failed. Fix anything it reports before the real run.

## The Mac run

```bash
make mac
```

Before starting: plug in the charger, turn Low Power Mode off, quit other apps, and expect a sudo prompt (for `powermetrics`). The script checks power and Low Power Mode itself, prints a time estimate, builds the harness in Release with `xcodebuild` (so the Metal shaders are compiled), downloads every pinned model revision once, and then runs self-check, burst, library check, sustained and quality. Each burst block is a fresh process. At the end it regenerates the CSV, statistics, charts and README numbers, unless a publication gate fails, in which case it says which.

`SEED=123 make mac` reuses a schedule; `SUITES="burst" scripts/run_mac.sh` runs a subset.

## The iPhone run

```bash
DEVICE="Your iPhone" TEAM=ABCDE12345 make iphone
```

`DEVICE` is a name or identifier from `xcrun devicectl list devices`; `TEAM` is your team id (Xcode, Settings, Accounts). The script generates the Xcode project, builds and installs the app, has the phone download the models (it needs network for this step), then asks you to prepare the phone:

* airplane mode on, then Wi-Fi back on (the Mac drives the app over the network)
* charger unplugged, Low Power Mode off, brightness fixed
* the app in front (it keeps the screen awake by itself)

It then launches each suite and polls the app's heartbeat. If iOS kills the app (usually out of memory), the script relaunches it; the app records the dead block as `killed`, skips that variant and continues. Raw files are copied to `results/raw/<env-id>/`.

You can also run suites from the app's buttons and copy `results/` from the Files tab of the phone in Finder into `results/raw/`.

## Regenerate everything

```bash
make report     # results/raw -> csv -> summary tables, SUMMARY.md, figures, README block
make simulate   # the coverage simulation and its chart
```

Both are deterministic: the same inputs give the same bytes.

## Publication gates

`make report` refuses to publish when:

| Gate | Why |
|---|---|
| a row was built from an uncommitted tree (`-dirty`), an unknown commit, or a commit not in this repository | the number must point at code anyone can check out |
| it was measured with a different `config/bench.json` | same models, revisions and protocol |
| it was measured in Low Power Mode | clocks differ |
| a device with burst data has no passing self-check (two identical blocks within 3%) | the setup is not stable enough to compare anything |
| harness and library `generate()` disagree by more than 5% for a variant | the harness would not be measuring what an app gets |
| `analysis/`, `config/`, `prompts/` or `quality/` have uncommitted changes | the code that turns data into numbers must be committed too |

Fix the cause, rerun, and the gate passes.

## Troubleshooting

* **`bench download` fails on a revision:** the pinned commit in `config/bench.json` no longer exists on Hugging Face. Pick the new commit from the model page and update the config; that changes the config hash, so earlier results will no longer publish with it, which is intended.
* **Energy columns are empty with `capture_error`:** look at `results/raw/<env>/power_capture.log`.
* **The app shows `not downloaded`:** iOS may purge caches. Run the `download` suite again.
