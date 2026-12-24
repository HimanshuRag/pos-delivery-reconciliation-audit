#!/usr/bin/env python3
"""Run the multi-channel POS / Deliveroo / Uber Eats reconciliation end to end.

    !!! All transaction ledgers are REALISTIC SYNTHETIC DATA generated with a fixed
    seed by scripts/generate_synthetic_data.py. !!!

Steps
  1. Generate the synthetic raw CSVs if missing (or if --regenerate is given).
  2. Load the six raw CSVs into a local SQLite database
     (default: ../_raw/pos-reconciliation/pos_reconciliation.db, outside the repo).
  3. Execute sql/01 .. sql/04 in order.
  4. Export summary tables to outputs/tables/*.csv.
  5. Render four executive charts as PNG and SVG in outputs/charts/.

Usage
  python src/run_reconciliation.py [--regenerate] [--db PATH]
"""
from __future__ import annotations

import argparse
import sqlite3
import subprocess
import sys
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402
import pandas as pd  # noqa: E402
from matplotlib.colors import LinearSegmentedColormap  # noqa: E402
from matplotlib.lines import Line2D  # noqa: E402
from matplotlib.patches import Patch  # noqa: E402
from matplotlib.ticker import FuncFormatter  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[1]
RAW_DIR = REPO_ROOT / "data" / "raw"
GENERATOR = REPO_ROOT / "scripts" / "generate_synthetic_data.py"
SQL_DIR = REPO_ROOT / "sql"
TABLE_DIR = REPO_ROOT / "outputs" / "tables"
CHART_DIR = REPO_ROOT / "outputs" / "charts"
DEFAULT_DB = REPO_ROOT.parent / "_raw" / "pos-reconciliation" / "pos_reconciliation.db"

RAW_TABLES = {
    "store_master.csv": "raw_store_master",
    "contract_rate_card.csv": "raw_contract_rate_card",
    "pos_orders.csv": "raw_pos_orders",
    "deliveroo_settlements.csv": "raw_deliveroo_settlements",
    "ubereats_payouts.csv": "raw_ubereats_payouts",
    "bank_deposits.csv": "raw_bank_deposits",
}

NAVY = "#1f3b5c"
TEAL = "#2a9d8f"
RED = "#c0504d"
AMBER = "#e0a030"
GREY = "#8c96a0"
LIGHT = "#d9e2ea"
GREEN = "#4f8a5b"

SOURCE_NOTE = "Source: realistic synthetic data (seed 20260101), Jan-Jun 2026, 4 stores. outputs/tables/"


# --------------------------------------------------------------------------- pipeline
def ensure_raw(regenerate: bool) -> None:
    missing = [f for f in RAW_TABLES if not (RAW_DIR / f).exists()]
    if regenerate or missing:
        print("Generating synthetic raw data..." if not missing else f"Missing raw files {missing}; generating...")
        subprocess.run([sys.executable, str(GENERATOR), "--out-dir", str(RAW_DIR)], check=True)


def load_raw(con: sqlite3.Connection) -> None:
    for fname, table in RAW_TABLES.items():
        df = pd.read_csv(RAW_DIR / fname, dtype=str, keep_default_na=False)
        df.to_sql(table, con, if_exists="replace", index=False)
        print(f"  loaded {fname} -> {table}: {len(df):,} rows")


def run_sql(con: sqlite3.Connection) -> None:
    for path in sorted(SQL_DIR.glob("*.sql")):
        con.executescript(path.read_text(encoding="utf-8"))
        con.commit()
        print(f"  ran {path.relative_to(REPO_ROOT)}")


EXPORTS = {
    "dq_rule_results": "SELECT rule_id, source_system, dq_dimension, severity, rule_description, records_checked, failed_records, pass_rate_pct, rule_status FROM dq_rule_results_scored ORDER BY rule_id",
    "dq_source_scorecard": "SELECT * FROM dq_source_scorecard ORDER BY source_system",
    "dq_quarantine": "SELECT * FROM dq_quarantine ORDER BY source_system, record_id",
    "recon_exception_summary": "SELECT * FROM recon_exception_summary",
    "recon_tolerance_summary": "SELECT * FROM recon_tolerance_summary ORDER BY tolerance_band",
    "recon_bank_batch": "SELECT * FROM recon_bank_batch ORDER BY payout_week_end, payout_batch_id",
    "recon_bank_summary": "SELECT * FROM recon_bank_summary",
    "recon_three_way_summary": "SELECT * FROM recon_three_way_summary",
    "exception_register": "SELECT * FROM exception_register",
    "leakage_by_exception_type": "SELECT * FROM leakage_by_exception_type",
    "leakage_by_channel": "SELECT * FROM leakage_by_channel",
    "leakage_channel_summary": "SELECT * FROM leakage_channel_summary",
    "leakage_by_store": "SELECT * FROM leakage_by_store",
    "leakage_by_month": "SELECT * FROM leakage_by_month",
    "leakage_channel_exception_matrix": "SELECT * FROM leakage_channel_exception_matrix",
    "commission_contract_audit": "SELECT * FROM commission_contract_audit",
    "commission_rate_mismatch_detail": "SELECT * FROM commission_rate_mismatch_detail",
    "root_cause_summary": "SELECT * FROM root_cause_summary",
    "kpi_executive_summary": "SELECT * FROM kpi_executive_summary ORDER BY kpi_order",
    "store_dq_scorecard": "SELECT * FROM store_dq_scorecard",
    "monthly_variance_trend": "SELECT * FROM monthly_variance_trend",
    "reconciliation_waterfall": "SELECT * FROM reconciliation_waterfall ORDER BY step_order",
}


def export_tables(con: sqlite3.Connection) -> dict[str, pd.DataFrame]:
    TABLE_DIR.mkdir(parents=True, exist_ok=True)
    out = {}
    for name, query in EXPORTS.items():
        df = pd.read_sql_query(query, con)
        df.to_csv(TABLE_DIR / f"{name}.csv", index=False, lineterminator="\n")
        out[name] = df
        print(f"  wrote outputs/tables/{name}.csv ({len(df)} rows)")
    return out


# ----------------------------------------------------------------------------- charts
def gbp(x: float, _pos=None) -> str:
    sign = "-" if x < 0 else ""
    x = abs(x)
    if x >= 1000:
        return f"{sign}£{x:,.0f}"
    return f"{sign}£{x:,.0f}"


def money(x: float) -> str:
    return f"{'-' if x < 0 else ''}£{abs(x):,.2f}"


def style() -> None:
    plt.rcParams.update({
        "font.family": "DejaVu Sans",
        "font.size": 10.5,
        "axes.titlesize": 15,
        "axes.titleweight": "bold",
        "axes.labelsize": 11,
        "axes.edgecolor": "#b8c0c8",
        "axes.spines.top": False,
        "axes.spines.right": False,
        "axes.grid": True,
        "grid.color": "#e3e8ec",
        "grid.linewidth": 0.8,
        "figure.facecolor": "white",
        "axes.facecolor": "white",
        "svg.fonttype": "none",
    })


def save(fig, name: str) -> None:
    CHART_DIR.mkdir(parents=True, exist_ok=True)
    for ext in ("png", "svg"):
        path = CHART_DIR / f"{name}.{ext}"
        fig.savefig(path, dpi=160, bbox_inches="tight", facecolor="white")
        print(f"  wrote outputs/charts/{path.name} ({path.stat().st_size / 1024:.0f} KB)")
    plt.close(fig)


def titles(fig, title: str, subtitle: str, note: str) -> None:
    fig.suptitle(title, x=0.01, ha="left", fontsize=16, fontweight="bold", color=NAVY)
    fig.text(0.01, 0.925, subtitle, ha="left", fontsize=11, color="#444444")
    fig.text(0.01, -0.01, note, ha="left", fontsize=8.5, color="#666666")


def chart_waterfall(wf: pd.DataFrame) -> None:
    wf = wf.sort_values("step_order").reset_index(drop=True)
    labels = [
        "Expected net payout\n(POS base price x contract\nmarkup and commission)",
        "Commission\novercharge",
        "Price / markup\ndrift",
        "VAT base drift\n(favourable)",
        "Rounding\nresidual",
        "Platform net payout\n(POS-matched orders)",
        "Orders missing\nfrom POS",
        "Platform statement\nnet payout",
        "Bank\nshort-pay",
        "Bank credits\nreceived",
    ]
    fig, ax = plt.subplots(figsize=(14.5, 7.6))
    # Running level after each step
    levels, run = [], 0.0
    for _, r in wf.iterrows():
        amt = float(r["amount_gbp"])
        run = amt if r["step_type"] in ("total", "subtotal") else run + amt
        levels.append(run)
    base = 148000.0  # broken axis: totals are ~GBP 148K, adjustments are hundreds of pounds
    x = np.arange(len(wf))
    prev = None
    for i, r in wf.iterrows():
        amt = float(r["amount_gbp"])
        lvl = levels[i]
        if r["step_type"] in ("total", "subtotal"):
            color = NAVY if r["step_type"] == "total" else "#4f6d8c"
            ax.bar(i, lvl - base, bottom=base, color=color, width=0.62, zorder=3)
            ax.text(i, lvl + 22, money(amt), ha="center", va="bottom", fontsize=10, fontweight="bold", color=NAVY)
        else:
            start = prev
            lo_, hi_ = min(start, lvl), max(start, lvl)
            color = RED if amt < 0 else (GREEN if r["step_type"] == "increase" else GREY)
            ax.bar(i, hi_ - lo_, bottom=lo_, color=color, width=0.62, zorder=3)
            txt = ("+" if amt > 0 else "\u2212") + money(abs(amt))
            ax.text(i, hi_ + 22, txt, ha="center", va="bottom", fontsize=10, fontweight="bold",
                    color=RED if amt < 0 else (GREEN if amt > 0 else "#555555"))
        if i < len(wf) - 1:
            ax.plot([i + 0.31, i + 1 - 0.31], [lvl, lvl], color="#7f8b96", lw=0.9, ls="--", zorder=2)
        prev = lvl
    ax.set_ylim(base, max(levels) + 420)
    ax.set_xlim(-0.6, len(wf) - 0.4)
    ax.set_xticks(x)
    ax.set_xticklabels(labels, fontsize=9.2)
    ax.yaxis.set_major_formatter(FuncFormatter(lambda v, _p: f"£{v:,.0f}"))
    ax.set_ylabel("GBP (axis starts at £148,000)")
    ax.grid(axis="x", visible=False)
    ax.set_axisbelow(True)
    ax.plot([-0.012, 0.012], [-0.015, 0.015], transform=ax.transAxes, color="#333333", lw=1.2, clip_on=False)
    ax.plot([-0.012, 0.012], [-0.03, 0.0], transform=ax.transAxes, color="#333333", lw=1.2, clip_on=False)
    exp = float(wf.loc[0, "amount_gbp"])
    bank = float(wf.loc[len(wf) - 1, "amount_gbp"])
    rec = float(-wf.loc[wf["step"].isin(["Commission overcharge", "Price / markup drift", "Bank short-pay"]), "amount_gbp"].sum())
    ax.text(0.30, 0.80,
            f"Recoverable dispute value = commission overcharge + price/markup drift + bank short-pay = {money(rec)}\n"
            f"Net gap, expected payout to bank received: {money(exp - bank)}",
            transform=ax.transAxes, ha="left", va="top", fontsize=9.5, color="#333333",
            bbox=dict(boxstyle="round,pad=0.5", fc="#f5f7f9", ec="#c9d2da"))
    handles = [Patch(color=NAVY, label="Total"), Patch(color="#4f6d8c", label="Subtotal"),
               Patch(color=RED, label="Reduction (leakage)"), Patch(color=GREEN, label="Increase"),
               Patch(color=GREY, label="Rounding residual")]
    ax.legend(handles=handles, loc="upper right", frameon=False, ncol=3)
    fig.subplots_adjust(top=0.86, bottom=0.14)
    titles(fig, "Three-way reconciliation bridge: expected payout to cash received",
           "Expected net payout rebuilt from POS base prices and the contract rate card, bridged to platform statements and bank credits",
           SOURCE_NOTE + "reconciliation_waterfall.csv. Y-axis is broken (starts at £148,000) so adjustments of a few hundred pounds are visible.")
    save(fig, "01_reconciliation_waterfall_bridge")


def chart_leakage(mat: pd.DataFrame, by_type: pd.DataFrame) -> None:
    mat = mat.sort_values("platform").reset_index(drop=True)
    names = {"DELIVEROO": "Deliveroo", "UBER_EATS": "Uber Eats"}
    cats = [("commission_overcharge_gbp", "Commission overcharge", RED),
            ("bank_short_pay_gbp", "Bank short-pay", AMBER),
            ("price_markup_drift_gbp", "Price / markup drift", "#d98c5f")]
    fig, (ax, ax2) = plt.subplots(1, 2, figsize=(14.5, 7.2), gridspec_kw={"width_ratios": [1, 1.25]})
    x = np.arange(len(mat))
    bottom = np.zeros(len(mat))
    for col, label, color in cats:
        vals = mat[col].astype(float).values
        ax.bar(x, vals, bottom=bottom, color=color, width=0.55, label=label, zorder=3)
        for i, v in enumerate(vals):
            if v >= 30:
                ax.text(i, bottom[i] + v / 2, money(v), ha="center", va="center", color="white", fontsize=9.5, fontweight="bold")
            else:
                ax.annotate(money(v), (i + 0.28, bottom[i] + v / 2), xytext=(i + 0.36, bottom[i] + v / 2),
                            ha="left", va="center", fontsize=9, color="#333333")
        bottom += vals
    for i, tot in enumerate(mat["recoverable_leakage_gbp"].astype(float)):
        ax.text(i, tot + 12, f"Total {money(tot)}", ha="center", va="bottom", fontsize=10.5, fontweight="bold", color=NAVY)
    ax.set_xticks(x)
    ax.set_xticklabels([names.get(p, p) for p in mat["platform"]], fontsize=11)
    ax.set_ylim(0, max(bottom) * 1.18)
    ax.yaxis.set_major_formatter(FuncFormatter(gbp))
    ax.set_ylabel("Recoverable leakage (GBP)")
    ax.set_title("Recoverable dispute value by channel", loc="left", fontsize=12.5, color=NAVY)
    ax.legend(frameon=False, loc="upper left")
    ax.grid(axis="x", visible=False)
    ax.set_xlim(-0.55, len(mat) - 0.25)

    bt = by_type.sort_values("value_gbp").reset_index(drop=True)
    class_colors = {"Recoverable leakage": RED, "Books discrepancy": NAVY, "Unrecorded sales": TEAL, "Favourable variance": GREEN}
    pretty = {"COMMISSION_OVERCHARGE": "Commission overcharge", "BANK_SHORT_PAY": "Bank short-pay",
              "PRICE_MARKUP_DRIFT": "Price / markup drift", "REFUND_ASYMMETRY": "Refund asymmetry (POS overstated)",
              "DUPLICATE_POS_ENTRY": "Duplicate POS entries (POS overstated)", "MISSING_POS_SYNC": "Missing POS sync (unrecorded)",
              "VAT_BASE_DRIFT": "VAT base drift (undercharge)"}
    y = np.arange(len(bt))
    ax2.barh(y, bt["value_gbp"].astype(float), color=[class_colors[c] for c in bt["effect_class"]], zorder=3, height=0.62)
    for i, r in bt.iterrows():
        ax2.text(float(r["value_gbp"]) + 25, i, f"{money(float(r['value_gbp']))}  ({int(r['affected_records'])} records)",
                 va="center", fontsize=9.5, color="#333333")
    ax2.set_yticks(y)
    ax2.set_yticklabels([pretty.get(e, e) for e in bt["effect_type"]], fontsize=10)
    ax2.set_xlim(0, float(bt["value_gbp"].max()) * 1.38)
    ax2.xaxis.set_major_formatter(FuncFormatter(gbp))
    ax2.set_xlabel("Financial effect (GBP)")
    ax2.set_title("All exception effects by type and class", loc="left", fontsize=12.5, color=NAVY)
    ax2.grid(axis="y", visible=False)
    ax2.legend(handles=[Patch(color=c, label=k) for k, c in class_colors.items()], frameon=False, loc="lower right")
    fig.subplots_adjust(top=0.84, bottom=0.1, wspace=0.42)
    titles(fig, "Exception leakage by channel and exception type",
           "Recoverable disputes are small per order but systematic; POS book discrepancies from refunds and duplicate entries are larger",
           SOURCE_NOTE + "leakage_channel_exception_matrix.csv, leakage_by_exception_type.csv")
    save(fig, "02_exception_leakage_by_channel")


def chart_heatmap(sc: pd.DataFrame) -> None:
    cols = [("completeness_score", "Completeness\n(POS sync)"), ("uniqueness_score", "Uniqueness\n(no duplicates)"),
            ("accuracy_score", "Accuracy\n(fees & prices)"), ("refund_integrity_score", "Refund\nintegrity"),
            ("timeliness_score", "Timeliness\n(date cut-off)"), ("overall_dq_score", "Overall DQ\nscore")]
    data = sc[[c for c, _ in cols]].astype(float).values
    fig, ax = plt.subplots(figsize=(12.5, 6.2))
    cmap = LinearSegmentedColormap.from_list("dq", ["#c0504d", "#f2c879", "#2a9d8f"])
    vmin, vmax = np.floor(data.min()) - 0.5, 100.0
    im = ax.imshow(data, cmap=cmap, vmin=vmin, vmax=vmax, aspect="auto")
    ax.set_xticks(range(len(cols)))
    ax.set_xticklabels([lbl for _, lbl in cols], fontsize=10)
    ax.xaxis.tick_top()
    ax.set_yticks(range(len(sc)))
    ax.set_yticklabels([f"{r.store_name}\n({int(r.platform_orders):,} orders)" for r in sc.itertuples()], fontsize=10.5)
    for i in range(data.shape[0]):
        for j in range(data.shape[1]):
            v = data[i, j]
            rel = (v - vmin) / (vmax - vmin)
            ax.text(j, i, f"{v:.2f}", ha="center", va="center", fontsize=11.5,
                    fontweight="bold" if j == data.shape[1] - 1 else "normal",
                    color="white" if rel < 0.25 or rel > 0.85 else "#1d1d1d")
    ax.axvline(len(cols) - 1.5, color="white", lw=4)
    for k in range(len(cols) + 1):
        ax.axvline(k - 0.5, color="white", lw=2)
    for k in range(len(sc) + 1):
        ax.axhline(k - 0.5, color="white", lw=2)
    ax.grid(False)
    for s in ax.spines.values():
        s.set_visible(False)
    ax.tick_params(length=0)
    cbar = fig.colorbar(im, ax=ax, fraction=0.035, pad=0.02)
    cbar.set_label("Score (100 = no defects)", fontsize=9.5)
    cbar.outline.set_visible(False)
    # side annotation: exception rate and recoverable leakage
    fig.subplots_adjust(top=0.74, bottom=0.12, left=0.12)
    titles(fig, "Store data-quality scorecard",
           "Component scores = % of platform orders free of each defect; overall = 25% completeness + 15% uniqueness + 30% accuracy + 15% refund integrity + 15% timeliness",
           SOURCE_NOTE + "store_dq_scorecard.csv. Colour scale is stretched across the observed range.")
    save(fig, "03_store_dq_scorecard_heatmap")


def chart_monthly(m: pd.DataFrame) -> None:
    m = m.sort_values("order_month").reset_index(drop=True)
    labels = [pd.Timestamp(d + "-01").strftime("%b %Y") for d in m["order_month"]]
    x = np.arange(len(m))
    fig, ax = plt.subplots(figsize=(13, 7.2))
    series = [("commission_overcharge_gbp", "Commission overcharge", RED),
              ("bank_short_pay_gbp", "Bank short-pay", AMBER),
              ("price_markup_drift_gbp", "Price / markup drift", "#d98c5f")]
    bottom = np.zeros(len(m))
    for col, label, color in series:
        vals = m[col].astype(float).values
        ax.bar(x, vals, bottom=bottom, color=color, width=0.58, label=label, zorder=3)
        bottom += vals
    for i, tot in enumerate(m["recoverable_leakage_gbp"].astype(float)):
        ax.text(i, tot + 5, money(tot), ha="center", va="bottom", fontsize=10, fontweight="bold", color=NAVY)
    # headroom keeps bar totals below the auto-match labels on the secondary axis
    ax.set_ylim(0, float(m["recoverable_leakage_gbp"].max()) * 2.3)
    ax.yaxis.set_major_formatter(FuncFormatter(gbp))
    ax.set_ylabel("Recoverable leakage identified (GBP)")
    ax.set_xticks(x)
    ax.set_xticklabels(labels)
    ax.grid(axis="x", visible=False)
    ax.set_axisbelow(True)

    ax2 = ax.twinx()
    ax2.plot(x, m["auto_match_rate_pct"].astype(float), color=NAVY, marker="o", lw=2.2, label="Auto-match rate (%)", zorder=4)
    ax2.plot(x, m["exception_rate_pct"].astype(float), color=TEAL, marker="s", lw=2.0, ls="--", label="Exception rate (%)", zorder=4)
    for i, r in m.iterrows():
        ax2.annotate(f"{r['auto_match_rate_pct']:.2f}%", (i, r["auto_match_rate_pct"]), xytext=(0, 9),
                     textcoords="offset points", ha="center", fontsize=9, color=NAVY, fontweight="bold")
        ax2.annotate(f"{r['exception_rate_pct']:.2f}%", (i, r["exception_rate_pct"]), xytext=(0, 9),
                     textcoords="offset points", ha="center", fontsize=9, color="#1f7a6e",
                     bbox=dict(boxstyle="round,pad=0.15", fc="white", ec="none", alpha=0.85))
    ax2.set_ylim(0, 118)
    ax2.set_ylabel("Rate (% of platform orders)")
    ax2.grid(False)
    ax2.spines["top"].set_visible(False)
    h1, l1 = ax.get_legend_handles_labels()
    h2, l2 = ax2.get_legend_handles_labels()
    ax.legend(h1 + h2, l1 + l2, frameon=False, loc="upper center", ncol=5, bbox_to_anchor=(0.5, 1.0), fontsize=9.5)
    fig.subplots_adjust(top=0.85, bottom=0.1)
    titles(fig, "Monthly recoverable variance and reconciliation performance",
           "Stacked bars: recoverable leakage by month. Lines: auto-match rate and exception rate (incl. timing exceptions)",
           SOURCE_NOTE + "monthly_variance_trend.csv")
    save(fig, "04_monthly_variance_and_recovery_trend")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--regenerate", action="store_true", help="regenerate the synthetic raw CSVs")
    ap.add_argument("--db", type=Path, default=DEFAULT_DB, help="SQLite database path")
    args = ap.parse_args()

    ensure_raw(args.regenerate)
    args.db.parent.mkdir(parents=True, exist_ok=True)
    if args.db.exists():
        args.db.unlink()
    print(f"Database: {args.db}")
    con = sqlite3.connect(args.db)
    try:
        load_raw(con)
        print("Running SQL...")
        run_sql(con)
        print("Exporting tables...")
        t = export_tables(con)
    finally:
        con.close()

    print("Rendering charts...")
    style()
    chart_waterfall(t["reconciliation_waterfall"])
    chart_leakage(t["leakage_channel_exception_matrix"], t["leakage_by_exception_type"])
    chart_heatmap(t["store_dq_scorecard"])
    chart_monthly(t["monthly_variance_trend"])
    print("Done.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
