#!/usr/bin/env python3
"""Verify README/docs figures against outputs/tables and chart artefacts.

1. Key figures are recomputed from outputs/tables/*.csv and their formatted text
   must appear in README.md and the docs.
2. Every markdown table row in README.md / docs that cites a source CSV is checked:
   each numeric cell must exist in that CSV (after rounding to 2 dp).
3. All 4 charts exist as non-empty PNG and SVG.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

import pandas as pd

ROOT = Path(__file__).resolve().parents[1]
T = ROOT / "outputs" / "tables"
errors: list[str] = []


def fmt(x, kind):
    if kind == "int":
        return f"{int(round(x)):,}"
    if kind == "gbp":
        return f"{x:,.2f}"
    if kind == "pct":
        return f"{x:.2f}%"
    return str(x)


def kpi(name):
    k = pd.read_csv(T / "kpi_executive_summary.csv")
    return float(k.loc[k.kpi == name, "value"].iloc[0])


def cell(file, where: dict, col):
    df = pd.read_csv(T / file)
    for c, v in where.items():
        df = df[df[c] == v]
    return float(df[col].iloc[0])


checks = [
    ("Platform orders (Deliveroo + Uber Eats)", "int", "8,285"),
    ("Underlying orders simulated", "int", None),
    ("Auto-matched orders (primary status MATCHED)", "int", None),
    ("Auto-match rate", "pct", None),
    ("Exception rate (incl. timing)", "pct", None),
    ("Platform net payout", "gbp", None),
    ("Bank credits received", "gbp", None),
    ("Commission overcharge", "gbp", None),
    ("Bank short-pay", "gbp", None),
    ("Price / markup drift", "gbp", None),
    ("Recoverable dispute value", "gbp", None),
    ("Recoverable dispute value as % of platform net payout", "pct3", None),
    ("Refund asymmetry POS overstatement", "gbp", None),
    ("Duplicate POS entry overstatement", "gbp", None),
    ("Bank settlement timeliness", "pct", None),
]
readme = (ROOT / "README.md").read_text()
docs = {p.name: p.read_text() for p in (ROOT / "docs").glob("*.md")}
alltext = readme + "".join(docs.values())

for name, kind, _ in checks:
    val = kpi(name)
    s = f"{val:.3f}%" if kind == "pct3" else fmt(val, kind)
    ok = s in alltext
    print(f"  KPI {name!r} = {s}: {'found' if ok else 'MISSING'}")
    if not ok:
        errors.append(f"KPI {name} value {s} not cited")

# injected anomaly manifest vs detection (independent flags)
import sqlite3
db = ROOT.parent / "_raw" / "pos-reconciliation" / "pos_reconciliation.db"
con = sqlite3.connect(db)
man = pd.read_csv(ROOT / "data" / "raw" / "injected_anomalies.csv")
ro_missing = pd.read_sql("SELECT external_order_id FROM recon_order_level WHERE missing_pos_flag = 1", con).external_order_id
eff = pd.read_sql("SELECT effect_type, external_order_id FROM leakage_order_effects", con)
for m_type, e_type in [("COMMISSION_OVERCHARGE", "COMMISSION_OVERCHARGE"), ("REFUND_ASYMMETRY", "REFUND_ASYMMETRY"),
                       ("VAT_BASE_DRIFT", "VAT_BASE_DRIFT"), ("MARKUP_NOT_APPLIED", "PRICE_MARKUP_DRIFT"),
                       ("DUPLICATE_POS_ENTRY", "DUPLICATE_POS_ENTRY")]:
    a = set(man.loc[man.anomaly_type == m_type, "external_order_id"])
    b = set(eff.loc[eff.effect_type == e_type, "external_order_id"])
    missing = set(ro_missing)
    # Orders absent from the POS cannot be evaluated for POS-dependent effects; they are
    # reported as MISSING_POS_SYNC, so exclude them from the comparison.
    explained = (a - b) & missing
    print(f"  detection {m_type}: injected {len(a)}, detected {len(b)}, overlap {len(a & b)}, "
          f"missed but absent from POS {len(explained)}")
    if (a - b) - missing or (b - a):
        errors.append(f"detection mismatch for {m_type}: missed {len((a - b) - missing)}, extra {len(b - a)}")
ro = pd.read_sql("SELECT external_order_id, missing_pos_flag, timing_mismatch_flag FROM recon_order_level", con)
for m_type, flag in [("MISSING_POS_SYNC", "missing_pos_flag"), ("MIDNIGHT_CUTOFF", "timing_mismatch_flag")]:
    a = set(man.loc[man.anomaly_type == m_type, "external_order_id"])
    b = set(ro.loc[ro[flag] == 1, "external_order_id"])
    print(f"  detection {m_type}: injected {len(a)}, detected {len(b)}, overlap {len(a & b)}")
    if a != b:
        errors.append(f"detection mismatch for {m_type}")
bb = pd.read_sql("SELECT payout_batch_id, batch_status, deposit_delay_days FROM recon_bank_batch", con)
a = set(man.loc[man.anomaly_type == "BANK_SHORT_PAY", "reference"])
b = set(bb.loc[bb.batch_status == "BANK_SHORT_PAY", "payout_batch_id"])
print(f"  detection BANK_SHORT_PAY: injected {len(a)}, detected {len(b)}")
if a != b:
    errors.append("bank short pay mismatch")
a = set(man.loc[man.anomaly_type == "BANK_SETTLEMENT_LAG", "reference"])
b = set(bb.loc[bb.deposit_delay_days > 1, "payout_batch_id"])
print(f"  detection BANK_SETTLEMENT_LAG: injected {len(a)}, batches late {len(b)}, overlap {len(a & b)}")
if a != b:
    errors.append("settlement lag mismatch")

# markdown tables: numeric cells must exist in the cited source CSV
num_re = re.compile(r"^[+\-−]?£?\d[\d,]*\.?\d*%?$")
for md in [ROOT / "README.md", *sorted((ROOT / "docs").glob("*.md"))]:
    lines = md.read_text().splitlines()
    block: list[str] = []
    blocks: list[tuple[list[str], str]] = []
    for i, line in enumerate(lines):
        if line.startswith("|"):
            block.append(line)
        else:
            if block:
                after = " ".join(lines[i:i + 3])
                blocks.append((block, after))
                block = []
    if block:
        blocks.append((block, ""))
    for block, after in blocks:
        srcs = re.findall(r"(\w+)\.csv", after)
        if not srcs or "Source" not in after:
            continue
        vals = set()
        for s in srcs:
            df = pd.read_csv(T / f"{s}.csv")
            for col in df.columns:
                for v in df[col]:
                    if isinstance(v, (int, float)) and pd.notna(v):
                        vals.add(round(float(v), 2))
                        vals.add(round(float(v) * 100, 2))  # rates stored as decimals, shown as %
        for row in block:
            for c in [c.strip() for c in row.strip("|").split("|")]:
                c2 = c.replace("**", "")
                if not num_re.match(c2):
                    continue
                v = float(c2.replace("£", "").replace(",", "").replace("%", "").replace("+", "").replace("−", "-"))
                if round(v, 2) not in vals and round(abs(v), 2) not in vals:
                    errors.append(f"{md.name}: table value {c2} not found in {srcs}")
    print(f"  checked markdown tables in {md.name}")

# derived figures cited in docs
derived = {
    "3,075.28": kpi("Refund asymmetry POS overstatement") + kpi("Duplicate POS entry overstatement"),
    "1,916.82": kpi("Recoverable dispute value") * 2,
}
for s, v in derived.items():
    if f"{v:,.2f}" != s or s not in alltext:
        errors.append(f"derived figure {s} wrong or missing (computed {v:,.2f})")
print("  derived figures checked:", {k: round(v, 2) for k, v in derived.items()})

for n in ["01_reconciliation_waterfall_bridge", "02_exception_leakage_by_channel",
          "03_store_dq_scorecard_heatmap", "04_monthly_variance_and_recovery_trend"]:
    for ext in ("png", "svg"):
        p = ROOT / "outputs" / "charts" / f"{n}.{ext}"
        size = p.stat().st_size if p.exists() else 0
        print(f"  chart {p.name}: {size:,} bytes")
        if size < 5000:
            errors.append(f"chart missing or too small: {p.name}")

if errors:
    print("\nFAILED:")
    for e in errors:
        print("  -", e)
    sys.exit(1)
print("\nAll verification checks passed.")
