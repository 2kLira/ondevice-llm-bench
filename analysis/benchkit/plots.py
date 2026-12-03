"""Charts, drawn only from results/summary/*.csv (never from raw files).

Each chart is written twice, for light and dark backgrounds; the README
picks one with <picture> and prefers-color-scheme. Colors come from a
validated categorical palette: slot 1 (blue) is 4-bit and slot 2 (orange)
is 8-bit everywhere, so a quantization keeps its color across charts.
Text never uses series colors. One y scale per chart; devices are separate
panels with the SAME x scale, so a Mac and an iPhone panel can be compared
by eye.
"""

from __future__ import annotations

from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402
import pandas as pd  # noqa: E402

from .report import HEADLINE_PROMPT, READING_SPEED_TOK_S, device_label  # noqa: E402

THEMES = {
    "light": {"surface": "#ffffff", "text": "#191919", "muted": "#666666", "grid": "#e6e6e6",
              "band": "#f2f2f2", 4: "#257de0", 8: "#f47230"},
    "dark": {"surface": "#191919", "text": "#efefef", "muted": "#9c9c9c", "grid": "#333333",
             "band": "#262626", 4: "#338ced", 8: "#e76624"},
}
BITS_LABEL = {4: "4-bit", 8: "8-bit"}


def _style(ax, th):
    ax.set_facecolor(th["surface"])
    for side in ("top", "right", "left"):
        ax.spines[side].set_visible(False)
    ax.spines["bottom"].set_color(th["grid"])
    ax.tick_params(colors=th["muted"], labelsize=9, length=0)
    ax.grid(axis="x", color=th["grid"], linewidth=1)
    ax.set_axisbelow(True)


def _figure(th, ncols, nrows=1, w=5.2, h=3.0):
    fig, axes = plt.subplots(nrows, ncols, figsize=(w * ncols, h * nrows), squeeze=False)
    fig.patch.set_facecolor(th["surface"])
    return fig, axes


def _legend(fig, th, extra=()):
    handles = [plt.Line2D([], [], marker="o", linestyle="", markersize=7, color=th[b], label=BITS_LABEL[b])
               for b in (4, 8)] + list(extra)
    h = fig.get_figheight()
    leg = fig.legend(handles=handles, loc="upper left", ncol=len(handles), frameon=False, fontsize=9,
                     bbox_to_anchor=(0.0, 1 - 0.52 / h), borderaxespad=0.3)
    for t in leg.get_texts():
        t.set_color(th["text"])


HEADER_IN = 1.2  # inches reserved above the panels for title, subtitle and legend


def _title(fig, th, title, subtitle):
    """Title and subtitle at fixed distances (in inches) from the top edge."""
    h = fig.get_figheight()
    fig.text(0.01, 1 - 0.06 / h, title, ha="left", va="top", fontsize=12, fontweight="bold", color=th["text"])
    fig.text(0.01, 1 - 0.34 / h, subtitle, ha="left", va="top", fontsize=9, color=th["muted"])


def _top(fig) -> float:
    return 1 - HEADER_IN / fig.get_figheight()


def _save(fig, out: Path, name: str, theme: str) -> Path:
    out.mkdir(parents=True, exist_ok=True)
    path = out / (f"{name}.png" if theme == "light" else f"{name}-dark.png")
    fig.savefig(path, dpi=160, facecolor=fig.get_facecolor(), bbox_inches="tight")
    plt.close(fig)
    return path


def _devices(df):
    return [(env_id, device_label(g.iloc[0])) for env_id, g in df.groupby("env_id", sort=True)]


def headline(summary: pd.DataFrame, ratios: pd.DataFrame, out: Path, theme: str) -> Path | None:
    """Dot plot: decode tok/s per model, 4 vs 8 bit, one panel per device."""
    d = summary[(summary["metric"] == "decode_tok_s") & (summary["prompt_target"] == HEADLINE_PROMPT)]
    if d.empty:
        return None
    th = THEMES[theme]
    devices = _devices(d)
    models = sorted(d["model_key"].unique())
    xmax = float(np.nanmax(d["ci_hi"].fillna(d["value"]))) * 1.18
    fig, axes = _figure(th, len(devices), h=0.55 * len(models) + 1.9)
    for ax, (env_id, label) in zip(axes[0], devices):
        _style(ax, th)
        ax.axvspan(0, READING_SPEED_TOK_S, color=th["band"], zorder=0)
        ax.text(READING_SPEED_TOK_S, len(models) - 0.45, " slower than\n reading", fontsize=7, color=th["muted"],
                va="top")
        g = d[d["env_id"] == env_id]
        for i, model in enumerate(models):
            y = len(models) - 1 - i
            row = g[g["model_key"] == model].set_index("bits")
            if row.empty:
                continue
            if 4 in row.index and 8 in row.index:
                ax.plot([row.loc[4, "value"], row.loc[8, "value"]], [y, y], color=th["grid"], linewidth=2, zorder=1)
            for b in (4, 8):
                if b not in row.index:
                    continue
                r = row.loc[b]
                ax.plot([r["ci_lo"], r["ci_hi"]], [y, y], color=th[b], linewidth=2, alpha=0.5, zorder=2,
                        solid_capstyle="round")
                ax.scatter([r["value"]], [y], s=64, color=th[b], edgecolors=th["surface"], linewidths=2, zorder=3)
            rr = ratios[(ratios["env_id"] == env_id) & (ratios["model_key"] == model)
                        & (ratios["metric"] == "decode_tok_s") & (ratios["prompt_target"] == HEADLINE_PROMPT)] \
                if not ratios.empty else ratios
            if len(rr):
                ax.text(xmax * 0.995, y, rr["verdict"].iloc[0].replace("no detectable difference", "n.s."),
                        ha="right", va="center", fontsize=8, color=th["muted"])
        ax.set_yticks(range(len(models)))
        ax.set_yticklabels(list(reversed(models)), color=th["text"], fontsize=9)
        ax.set_xlim(0, xmax)
        ax.set_ylim(-0.6, len(models) - 0.4)
        ax.set_xlabel("decode tokens / second", color=th["muted"], fontsize=9)
        ax.set_title(label, loc="left", fontsize=10, color=th["text"])
    _title(fig, th, "Decode speed, 4-bit vs 8-bit",
           f"{HEADLINE_PROMPT}-token prompt, 256 generated tokens; lines are 95% intervals over blocks; "
           "right column: 4-bit / 8-bit")
    _legend(fig, th)
    fig.subplots_adjust(top=_top(fig), wspace=0.35)
    return _save(fig, out, "headline", theme)


def ttft(summary: pd.DataFrame, out: Path, theme: str) -> Path | None:
    d = summary[summary["metric"] == "ttft_s"]
    if d.empty:
        return None
    th = THEMES[theme]
    devices = _devices(d)
    models = sorted(d["model_key"].unique())
    ymax = float(np.nanmax(d["ci_hi"].fillna(d["value"]))) * 1.1
    fig, axes = _figure(th, len(models), nrows=len(devices), w=3.0, h=2.6)
    for ri, (env_id, label) in enumerate(devices):
        for ci, model in enumerate(models):
            ax = axes[ri][ci]
            _style(ax, th)
            ax.grid(axis="y", color=th["grid"], linewidth=1)
            g = d[(d["env_id"] == env_id) & (d["model_key"] == model)]
            for b in (4, 8):
                s = g[g["bits"] == b].sort_values("prompt_target")
                if s.empty:
                    continue
                ax.fill_between(s["prompt_target"], s["ci_lo"], s["ci_hi"], color=th[b], alpha=0.12, linewidth=0)
                ax.plot(s["prompt_target"], s["value"], color=th[b], linewidth=2, marker="o", markersize=5,
                        markeredgecolor=th["surface"], markeredgewidth=1.5)
            ax.set_xscale("log", base=2)
            ax.set_xticks(sorted(d["prompt_target"].unique()))
            ax.set_xticklabels([str(x) for x in sorted(d["prompt_target"].unique())])
            ax.set_ylim(0, ymax)
            if ri == 0:
                ax.set_title(model, fontsize=10, color=th["text"], loc="left")
            if ci == 0:
                ax.set_ylabel(f"{label}\nseconds", color=th["muted"], fontsize=9)
            if ri == len(devices) - 1:
                ax.set_xlabel("prompt tokens", color=th["muted"], fontsize=9)
    _title(fig, th, "Time to first token", "Prompt text to first token id, tokenization included; band = 95% interval")
    _legend(fig, th)
    fig.subplots_adjust(top=_top(fig), hspace=0.45, wspace=0.3)
    return _save(fig, out, "ttft", theme)


def sustained(sus_windows: pd.DataFrame, out: Path, theme: str) -> Path | None:
    """tok/s over time (median over reps per window); hollow markers = serious thermal state."""
    if sus_windows.empty:
        return None
    th = THEMES[theme]
    w = sus_windows.copy()
    w["minute"] = (w["t_offset_s"] // 30) * 0.5
    devices = _devices(w)
    models = sorted(w["model_key"].unique())
    ymax = float(w["tok_s"].max()) * 1.1
    fig, axes = _figure(th, len(models), nrows=len(devices), w=3.0, h=2.6)
    for ri, (env_id, label) in enumerate(devices):
        for ci, model in enumerate(models):
            ax = axes[ri][ci]
            _style(ax, th)
            ax.grid(axis="y", color=th["grid"], linewidth=1)
            g = w[(w["env_id"] == env_id) & (w["model_key"] == model)]
            for b in (4, 8):
                s = g[g["bits"] == b].groupby("minute").agg(tok_s=("tok_s", "median"), thermal=("thermal", "max"))
                if s.empty:
                    continue
                ax.plot(s.index, s["tok_s"], color=th[b], linewidth=2)
                hot = s[s["thermal"] >= 2]
                ax.scatter(hot.index, hot["tok_s"], s=30, facecolors=th["surface"], edgecolors=th[b], linewidths=1.5,
                           zorder=3)
            ax.set_ylim(0, ymax)
            if ri == 0:
                ax.set_title(model, fontsize=10, color=th["text"], loc="left")
            if ci == 0:
                ax.set_ylabel(f"{label}\ntokens / s", color=th["muted"], fontsize=9)
            if ri == len(devices) - 1:
                ax.set_xlabel("minutes", color=th["muted"], fontsize=9)
    hollow = plt.Line2D([], [], marker="o", linestyle="", markersize=6, markerfacecolor=th["surface"],
                        markeredgecolor=th["muted"], label="thermal state serious or worse")
    _title(fig, th, "Sustained use", "20 s generating, 10 s idle, for 10 minutes; median over repetitions")
    _legend(fig, th, extra=[hollow])
    fig.subplots_adjust(top=_top(fig), hspace=0.45, wspace=0.3)
    return _save(fig, out, "sustained", theme)


def memory(mem: pd.DataFrame, out: Path, theme: str) -> Path | None:
    if mem.empty or "footprint_peak_bytes" not in mem:
        return None
    m = mem[~mem["killed"].astype(bool)]
    if m.empty:
        return None
    th = THEMES[theme]
    devices = _devices(mem)
    models = sorted(mem["model_key"].unique())
    xmax = float(np.nanmax(np.r_[m["footprint_peak_bytes"].to_numpy(), m["jetsam_limit_bytes"].to_numpy()])) / 1e9 * 1.1
    fig, axes = _figure(th, len(devices), h=0.55 * len(models) + 1.9)
    for ax, (env_id, label) in zip(axes[0], devices):
        _style(ax, th)
        g = mem[mem["env_id"] == env_id]
        for i, model in enumerate(models):
            y = len(models) - 1 - i
            for b, dy in ((4, 0.12), (8, -0.12)):
                r = g[(g["model_key"] == model) & (g["bits"] == b)]
                if r.empty:
                    continue
                if r["killed"].astype(bool).any():
                    ax.text(0.02 * xmax, y + dy, f"{BITS_LABEL[b]}: app killed (see report)", fontsize=8,
                            color=th["text"], va="center")
                    continue
                r = r.iloc[0]
                ax.plot([0, r["footprint_peak_bytes"] / 1e9], [y + dy, y + dy], color=th[b], linewidth=6,
                        solid_capstyle="round")
                if pd.notna(r.get("jetsam_limit_bytes")):
                    ax.plot([r["jetsam_limit_bytes"] / 1e9] * 2, [y + dy - 0.1, y + dy + 0.1], color=th["text"],
                            linewidth=1.5)
        ax.set_yticks(range(len(models)))
        ax.set_yticklabels(list(reversed(models)), color=th["text"], fontsize=9)
        ax.set_xlim(0, xmax)
        ax.set_xlabel("GB", color=th["muted"], fontsize=9)
        ax.set_title(label, loc="left", fontsize=10, color=th["text"])
    tick = plt.Line2D([], [], marker="|", linestyle="", markersize=10, color=th["text"], label="iOS kill limit")
    _title(fig, th, "Peak process memory", "Longest prompt; on iPhone the tick is where iOS would kill the app")
    _legend(fig, th, extra=[tick])
    fig.subplots_adjust(top=_top(fig), wspace=0.35)
    return _save(fig, out, "memory", theme)


def quality(qcmp: pd.DataFrame, out: Path, theme: str) -> Path | None:
    if qcmp.empty:
        return None
    th = THEMES[theme]
    models = sorted(qcmp["model_key"].unique())
    fig, axes = _figure(th, 1, h=0.55 * len(models) + 1.9, w=6.0)
    ax = axes[0][0]
    _style(ax, th)
    for i, model in enumerate(models):
        y = len(models) - 1 - i
        r = qcmp[qcmp["model_key"] == model].iloc[0]
        for b, dy in ((4, 0.1), (8, -0.1)):
            ax.plot([100 * r[f"acc_{b}bit_lo"], 100 * r[f"acc_{b}bit_hi"]], [y + dy] * 2, color=th[b], linewidth=2,
                    alpha=0.5)
            ax.scatter([100 * r[f"acc_{b}bit"]], [y + dy], s=64, color=th[b], edgecolors=th["surface"], linewidths=2,
                       zorder=3)
        ax.text(101, y, "n.s." if r["verdict"] == "no detectable difference" else r["verdict"], fontsize=8,
                color=th["muted"], va="center")
    ax.set_yticks(range(len(models)))
    ax.set_yticklabels(list(reversed(models)), color=th["text"], fontsize=9)
    ax.set_xlim(0, 115)
    ax.set_xticks([0, 25, 50, 75, 100])
    ax.set_xlabel("% of tasks correct", color=th["muted"], fontsize=9)
    _title(fig, th, "Quality, 4-bit vs 8-bit", f"{int(qcmp['n_tasks'].max())} script-checked tasks, greedy; "
           "lines are 95% Wilson intervals; right: McNemar on discordant tasks")
    _legend(fig, th)
    fig.subplots_adjust(top=_top(fig))
    return _save(fig, out, "quality", theme)


def render_all(summary_dir: Path, csv_dir: Path, out: Path) -> list[Path]:
    def read(p):
        return pd.read_csv(p) if p.exists() and p.stat().st_size > 1 else pd.DataFrame()

    s = read(summary_dir / "burst.csv")
    r = read(summary_dir / "ratios_4_vs_8.csv")
    m = read(summary_dir / "memory.csv")
    q = read(summary_dir / "quality.csv")
    w = read(csv_dir / "sustained.csv")
    sessions = read(csv_dir / "sessions.csv")
    if not w.empty and not sessions.empty:
        w = w[w["session_id"].isin(set(sessions.loc[sessions["status"] == "ok", "session_id"]))]
    written = []
    for theme in THEMES:
        for p in (headline(s, r, out, theme) if not s.empty else None,
                  ttft(s, out, theme) if not s.empty else None,
                  sustained(w, out, theme),
                  memory(m, out, theme),
                  quality(q, out, theme)):
            if p:
                written.append(p)
    return written


SIM_COLORS = {"light": {"block": "#00b894", "run": "#6a4ce2"}, "dark": {"block": "#00a888", "run": "#9887ef"}}


def coverage(cov: pd.DataFrame, out: Path, theme: str) -> Path | None:
    """Simulated coverage of a nominal 95% interval: run-level vs block-level."""
    if cov.empty:
        return None
    th = THEMES[theme]
    col = SIM_COLORS[theme]
    fig, axes = _figure(th, 1, w=6.4, h=3.9)
    ax = axes[0][0]
    _style(ax, th)
    ax.grid(axis="y", color=th["grid"], linewidth=1)
    ax.axhline(95, color=th["muted"], linewidth=1)
    ax.text(float(cov["block_noise_pct"].median()), 93.2, "promised: 95%", fontsize=8, color=th["muted"],
            ha="center", va="top")
    x = cov["block_noise_pct"]
    for key, label in (("block", "blocks as the unit (this repo)"), ("run", "runs as the unit (per-run bootstrap)")):
        y = 100 * cov[f"{key}_level_coverage"]
        ax.plot(x, y, color=col[key], linewidth=2, marker="o", markersize=6, markeredgecolor=th["surface"],
                markeredgewidth=1.5)
        dy = 2.2 if key == "block" else 0
        ax.text(x.iloc[-1] + 0.12, y.iloc[-1] + dy, f"{label}\n{y.iloc[-1]:.0f}%", fontsize=8, color=th["text"],
                va="center")
    ax.set_xlim(x.min() - 0.2, x.max() + 2.4)
    low = min(50.0, 10 * np.floor(100 * cov[["run_level_coverage", "block_level_coverage"]].min().min() / 10) - 5)
    ax.set_ylim(low, 100)
    ax.set_xticks(list(x))
    ax.set_xticklabels([f"{v:g}%" for v in x])
    ax.set_xlabel("standard deviation of one model load's speed around its true value", color=th["muted"], fontsize=9)
    ax.set_ylabel("how often the interval contains the truth", color=th["muted"], fontsize=9)
    worst = 100 * cov["run_level_coverage"].iloc[-1]
    _title(fig, th, f"4-bit vs 8-bit LLM speedup: a \"95%\" interval that is right {worst:.0f}% of the time",
           f"Simulation, {int(cov['simulations'].iloc[0])} trials per point, fixed seed: 4-bit vs 8-bit with no real "
           "difference, 4 block pairs of 5 runs")
    fig.subplots_adjust(top=1 - 0.85 / fig.get_figheight())
    return _save(fig, out, "coverage", theme)
