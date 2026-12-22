import json
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

HERE = Path(__file__).resolve().parent
D = json.loads((HERE / "figures.json").read_text(encoding="utf-8"))

# Palette shared by all repos. OURS = our result; STOCK = baseline.
OURS, OURS_LIGHT, OURS_PALE = "#f47230", "#f9a77e", "#fcd3be"
STOCK, STOCK_DARK = "#8c8c8c", "#555555"
BLUE, SKY, GREEN, PURPLE = "#0072b2", "#56b4e9", "#009e73", "#cc79a7"
INK, MUTED = "#222222", "#666666"

plt.rcParams.update({
    "font.size": 11, "axes.titlesize": 12, "axes.labelsize": 11,
    "axes.edgecolor": "#cccccc", "axes.labelcolor": MUTED, "text.color": INK,
    "xtick.color": MUTED, "ytick.color": INK, "figure.dpi": 150, "savefig.dpi": 150,
    "axes.spines.top": False, "axes.spines.right": False, "axes.spines.left": False,
    "font.family": "DejaVu Sans",
})


def clean(ax, grid="x"):
    ax.grid(axis=grid, color="#e6e6e6", lw=0.8)
    ax.set_axisbelow(True)
    ax.tick_params(length=0)


def finish(fig, name, source, y=-0.06):
    fig.text(0.01, y, source, fontsize=8.5, color=MUTED, ha="left", va="top")
    fig.savefig(HERE / name, bbox_inches="tight", pad_inches=0.2, facecolor="white")
    plt.close(fig)


def recovery_runs():
    d = D["recovery"]
    rows = d["rows"]
    fig, ax = plt.subplots(figsize=(7.6, 2.8))
    for i, r in enumerate(rows):
        y = len(rows) - 1 - i
        ax.barh(y, r["ok"], color=OURS, height=0.55, label="recovered" if i == 0 else None)
        ax.barh(y, r["failed"], left=r["ok"], color=STOCK, height=0.55, label="failed" if i == 0 else None)
        total = r["ok"] + r["failed"]
        ax.text(total + 2, y, f'{r["ok"]} ok, {r["failed"]} failed', va="center", fontsize=10.5)
    ax.set_yticks(range(len(rows)), [r["label"] for r in rows][::-1])
    ax.set_xlim(0, 175)
    ax.set_xlabel("recovery runs")
    clean(ax)
    ax.legend(frameon=False, loc="upper right")
    ax.set_title("17 of 17, then 129 failures against a healthy disk", loc="left", pad=12)
    finish(fig, "recovery-runs.png", "Source: ssd-recover.log counts quoted in docs/monitoring.md and docs/recovery.md, 2026-08/09.", y=-0.04)


recovery_runs()
