# Convenience targets. Everything here is also documented in docs/REPRODUCE.md.
PY ?= python3
BENCHKIT = PYTHONPATH=analysis $(PY) -m benchkit

.PHONY: test test-python test-swift smoke mac iphone report simulate contract

test: test-python test-swift

test-python:
	cd analysis && $(PY) -m pytest -q

test-swift:
	cd Packages/BenchCore && swift test

smoke:            ## ~30 minute end-to-end run on this Mac (results/smoke, never published)
	scripts/run_mac.sh --smoke

mac:              ## full Mac run, then regenerates the report
	scripts/run_mac.sh

iphone:           ## needs DEVICE=... TEAM=...
	scripts/run_iphone.sh

report:           ## regenerate CSV, statistics, charts and README numbers from results/raw
	$(BENCHKIT) --results results all

simulate:         ## regenerate the coverage simulation, its chart and README block
	$(BENCHKIT) --results results simulate

contract:         ## regenerate schema/fields.json after changing analysis/benchkit/schema.py
	$(BENCHKIT) contract
