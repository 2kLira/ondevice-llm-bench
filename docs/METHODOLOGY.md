# Methodology

This page says exactly what is measured, how, and what each number does and does not mean. The reasoning behind every choice, including the alternatives that were rejected, is in [DECISIONES.md](DECISIONES.md) (Spanish).

## What is measured

| Metric | Definition | Where it comes from |
|---|---|---|
| Time to first token (TTFT) | Wall time from the prompt *string* to the first generated token id. Includes the chat template and tokenization. | `RunRecord.ttftS` |
| Prefill speed | Prompt tokens divided by the time from tokenized prompt to first token. | `RunRecord.prefillTokS` |
| Decode speed | Exactly 256 tokens are generated; the rate is 255 intervals divided by the time from the first to the last token. | `RunRecord.decodeTokS` |
| MLX peak memory | `Memory.peakMemory`, reset before every run. | mlx-swift |
| Process footprint peak | `phys_footprint` from `task_vm_info`, sampled every 5 ms on a background thread during the run. This is the number iOS uses to kill apps. | `FootprintSampler` |
| iOS memory margin | `os_proc_available_memory()` at the start of a run, minus how much the footprint grew during it. | iPhone only |
| Decode energy | SoC power (CPU + GPU + ANE) from `powermetrics`, integrated over the decode window, minus the block's 10 s idle baseline, per generated token. | Mac only |
| Thermal state | `ProcessInfo.thermalState` at the start and end of every run, and of every sustained window. iOS does not expose temperatures in degrees. | both |
| Battery | `UIDevice.batteryLevel` at the start and end of each 10-minute sustained session. A coarse estimate, labelled as such. | iPhone only |
| Quality | 300 tasks checked by a script (JSON extraction, arithmetic, list reversal, word counts; half English, half Spanish), greedy decoding. | Mac only, see below |

Not measured: temperature in degrees, energy on the iPhone (no public per-process API), and prefill energy (a 128-token prefill on the M5 is shorter than one 100 ms power sample).

## How a run works

1. The prompt is cut from one fixed conversation ([prompts/conversation.json](../prompts/conversation.json)): system message, a user message with the first *N* words of a long set of notes, a short assistant reply, and a question. *N* is chosen per model so the rendered chat template has at most 128, 512 or 2048 tokens and is short by no more than max(8 tokens, 2%). Every model sees the same conversation; the exact token count is recorded.
2. Generation uses greedy decoding (temperature 0) and a fresh KV cache. No `ChatSession`, no prompt caching. Qwen3 runs with `enable_thinking: false`.
3. The harness iterates mlx-swift-lm's `TokenIterator` directly and ignores end-of-sequence tokens, so every model generates exactly 256 tokens. The clock is read only when `next()` returns; `next()` already pipelines the following step with `asyncEval`, so no synchronization is added. After the last token the GPU stream is drained outside the timed window.
4. Clocks are monotonic (`ContinuousClock`), anchored once per process to unix time so runs line up with power samples.

## Schedule and statistics

The unit of analysis is the **block**: one model load followed by 3 warmup runs (one per prompt length) and 15 measured runs (5 per length, shuffled). Runs inside a block are not independent, so no interval is ever computed over runs.

For each model there are 4 **pairs** of blocks, one 4-bit and one 8-bit, back to back, with the order alternating between pairs. Model order is shuffled with a recorded seed. Before every block the harness waits for `thermalState == nominal`, then 60 s, then records 10 s of idle power. On the Mac every block is a new process.

* A variant's value is the geometric mean of its block medians, with a 95% Student *t* interval over blocks.
* 4-bit vs 8-bit is the geometric mean of the per-pair ratios, with a 95% *t* interval over pairs. If the interval contains 1.0 the result is reported as **no detectable difference**.
* p10 and p90 over runs are shown as spread, never as an interval.
* Outliers (more than 5 scaled MADs from the median) are counted and kept.
* A simulation in the test suite checks that the paired interval covers the true ratio about 95% of the time when blocks differ from each other.

## Two regimes

**Burst** is the controlled comparison above: every block starts on a cool chip.

**Sustained** answers what happens after minutes of use. Each session lasts 10 minutes with a fixed duty cycle by *time* (20 s generating, 10 s idle) for every model, so a fast model does not get more rest than a slow one. Speed is recorded per window with the thermal state. Each variant runs 3 sessions in shuffled order; the report gives last-minute speed over first-minute speed with an interval over sessions.

## Guards against misleading numbers

* **Self-check.** The same variant is run as two identical blocks. If their medians differ by more than 3%, the report refuses to publish anything for that device.
* **Library cross-check.** Each variant also runs through mlx-swift-lm's public `generate()`. Its decode rate (corrected for counting N tokens over N − 1 intervals when it stops at the token limit) must agree with the harness within 5%, or the report refuses to publish.
* **No hand-picked headline.** The sentence at the top of the README is chosen by a fixed rule: among findings that beat their naive expectation (4-bit faster by the memory ratio, no throttling, equal accuracy), the one whose interval stays furthest from that expectation, after widening every interval for the number of candidates (Bonferroni). Memory in that sentence is MLX peak memory at the 512-token prompt; the README table shows whole-process peak at the longest prompt, and says so.
* **Same tokens everywhere.** A hash of the first 64 generated tokens is stored for every run, so the report can show whether the Mac and the iPhone produced identical output for the same input.
* **Provenance in every row.** Repository commit (marked `-dirty` if there were uncommitted changes), mlx-swift and mlx-swift-lm versions, Hugging Face revision of the weights, device identifier, OS version, config hash and schedule seed. The report refuses rows from a dirty or unknown build, or measured with a different `config/bench.json`.
* **Consistency.** Ingest recomputes every derived number from raw timestamps and rejects the file if they disagree, rejects duplicated records (a copied results file), and rejects overlapping power captures.
* **Failures are data.** An error, a block that never cooled down, or a process that died (on iPhone usually an out-of-memory kill) is written as a record and shown in the report; it is never dropped. A death is recorded as `killed`, because from inside the process the cause cannot be known.

## Quality check

The 4-bit vs 8-bit question cannot be answered by speed alone: 4-bit is always faster because decode is limited by memory bandwidth. So each variant answers 300 script-checked tasks, generated from a fixed seed and committed ([quality/tasks.jsonl](../quality/tasks.jsonl)); a test fails if the file differs from the generator's output. Accuracy has a Wilson interval; 4-bit vs 8-bit uses an exact McNemar test on the tasks where they disagree. There is no "keep 4-bit if it loses less than X points" rule: the report gives the difference and its uncertainty.

It runs on the Mac only. With greedy decoding and the same weights the output depends on the model, not the device, which the token hashes above check directly.

## Devices and settings

* **Mac:** plugged in, Low Power Mode off, `caffeinate`, no other apps. `powermetrics` runs on a pseudo-terminal and every sample is time-stamped on arrival; a capture whose samples arrive in bursts (buffered output) is rejected.
* **iPhone:** Release build, airplane mode with Wi-Fi back on (needed to drive it from the Mac), not charging, Low Power Mode off, fixed brightness, app in front with the screen kept awake. The app requests the `increased-memory-limit` entitlement, as on-device LLM apps normally do; this raises the point at which iOS kills the app, so it is stated next to every memory result.

## Known limitations

* One Mac and one iPhone: results describe those devices, not the chip families.
* On the Mac every block runs in a fresh process; on the iPhone all blocks of a suite share one app process (the model is released between blocks). Within-device comparisons are unaffected; cross-device ones should keep this in mind.
* SoC power is not wall power; display, SSD and the rest of the board are excluded.
* Text after an end-of-sequence token is meaningless, but its compute cost is the same, which is what decode speed measures.
* Product thresholds such as "8 tokens/s is reading speed" are shown as reference lines, not as findings of this benchmark.
