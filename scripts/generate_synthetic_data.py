#!/usr/bin/env python3
"""Deterministically generate realistic SYNTHETIC multi-channel ledgers.

    !!! SYNTHETIC DATA !!!
    Matched proprietary POS + Deliveroo + Uber Eats + bank settlement ledgers are
    not publicly available, so every transaction in data/raw/ is synthetic. It is
    produced by this script with a fixed seed (SEED = 20260101); re-running it
    reproduces byte-identical CSVs. Store names are real London / Manchester
    districts, but the restaurant group, orders, fees and settlements are fictitious.

Outputs (data/raw/)
    store_master.csv           4 restaurant locations
    contract_rate_card.csv     contracted commission tiers, markup and payout terms
    pos_orders.csv             restaurant POS ledger (all channels)
    deliveroo_settlements.csv  Deliveroo order-level settlement statement
    ubereats_payouts.csv       Uber Eats order-level payout statement (native column names)
    bank_deposits.csv          bank statement lines for platform payouts
    injected_anomalies.csv     ground-truth manifest of injected anomalies (for validation)

Usage
    python scripts/generate_synthetic_data.py [--out-dir data/raw] [--seed 20260101]
"""
from __future__ import annotations

import argparse
import csv
import random
from collections import defaultdict
from datetime import date, datetime, timedelta
from pathlib import Path

SEED = 20260101
START = date(2026, 1, 1)
END = date(2026, 6, 30)
VAT = 0.20
REPO_ROOT = Path(__file__).resolve().parents[1]

STORES = [
    # store_id, name, city, region, opened, daily base orders, avg basket multiplier
    ("ST01", "Soho", "London", "London", "2021-03-15", 24.0, 1.10),
    ("ST02", "Canary Wharf", "London", "London", "2022-06-01", 19.0, 1.05),
    ("ST03", "Shoreditch", "London", "London", "2020-09-10", 17.0, 0.95),
    ("ST04", "Manchester", "Manchester", "North West", "2023-02-20", 15.0, 0.90),
]

# Contracted terms (fictitious but modelled on typical UK marketplace agreements).
RATE_CARD = [
    # platform, tier, order_type, commission_rate, menu_markup_rate, effective_from, effective_to
    ("DELIVEROO", "STD", "STANDARD", 0.30, 0.15, "2025-07-01", "2026-12-31"),
    ("DELIVEROO", "PROMO", "PROMO", 0.25, 0.15, "2025-07-01", "2026-12-31"),
    ("DELIVEROO", "BUNDLE", "BUNDLE", 0.27, 0.15, "2025-07-01", "2026-12-31"),
    ("UBER_EATS", "STD", "STANDARD", 0.30, 0.12, "2025-07-01", "2026-12-31"),
    ("UBER_EATS", "PROMO", "PROMO", 0.25, 0.12, "2025-07-01", "2026-12-31"),
    ("UBER_EATS", "BUNDLE", "BUNDLE", 0.26, 0.12, "2025-07-01", "2026-12-31"),
]
PAYOUT_TERMS = {
    # platform: (payout weekday Mon=0, lag days after Sunday week end, bank narrative)
    "DELIVEROO": (1, 2, "DELIVEROO PAYMENTS UK"),
    "UBER_EATS": (2, 3, "UBER BV"),
}
MARKUP = {r[0]: r[4] for r in RATE_CARD}
CONTRACT = {(r[0], r[2]): r[3] for r in RATE_CARD}
STD_RATE = {p: CONTRACT[(p, "STANDARD")] for p in ("DELIVEROO", "UBER_EATS")}

# Simulated POS integration (webhook) outage windows: platform orders accepted on the
# tablet in these windows never reached the POS.
OUTAGES = [
    ("ST03", datetime(2026, 2, 14, 18, 0), datetime(2026, 2, 14, 21, 30)),
    ("ST01", datetime(2026, 3, 21, 19, 0), datetime(2026, 3, 21, 22, 0)),
    ("ST04", datetime(2026, 5, 9, 12, 0), datetime(2026, 5, 9, 14, 30)),
    ("ST02", datetime(2026, 6, 13, 18, 30), datetime(2026, 6, 13, 21, 0)),
]

DOW_FACTOR = [0.80, 0.80, 0.88, 0.95, 1.25, 1.40, 1.10]  # Mon..Sun


def r2(x: float) -> float:
    return round(x + 1e-9, 2)


def fmt_ts(ts: datetime) -> str:
    return ts.strftime("%Y-%m-%d %H:%M:%S")


def order_time(rng: random.Random, day: date) -> datetime:
    """Sample an order time with lunch / dinner peaks and a late-night tail."""
    bucket = rng.choices(["lunch", "afternoon", "dinner", "late", "midnight"], [0.22, 0.13, 0.50, 0.11, 0.04])[0]
    if bucket == "lunch":
        minute = int(rng.triangular(11 * 60 + 30, 14 * 60 + 30, 12 * 60 + 45))
    elif bucket == "afternoon":
        minute = rng.randint(14 * 60 + 30, 17 * 60 + 30)
    elif bucket == "dinner":
        minute = int(rng.triangular(17 * 60 + 30, 22 * 60, 19 * 60 + 30))
    elif bucket == "late":
        minute = rng.randint(22 * 60, 23 * 60 + 29)
    else:
        minute = rng.randint(23 * 60 + 30, 23 * 60 + 59)
    return datetime(day.year, day.month, day.day, minute // 60, minute % 60, rng.randint(0, 59))


def basket(rng: random.Random, mult: float) -> float:
    value = rng.lognormvariate(3.05, 0.42) * mult  # median ~ £21
    value = min(max(value, 7.5), 120.0)
    # menu prices usually end in .x0, .x5 or .x9
    return r2(round(value * 20) / 20)


def generate(seed: int) -> dict[str, list[dict]]:
    rng = random.Random(seed)
    orders: list[dict] = []
    day = START
    seq = 0
    counters = defaultdict(int)
    while day <= END:
        for store_id, _n, _c, _r, _o, base, mult in STORES:
            lam = base * DOW_FACTOR[day.weekday()]
            n = max(1, int(rng.gauss(lam, lam * 0.12) + 0.5))
            for _ in range(n):
                seq += 1
                channel = rng.choices(["IN_STORE", "DELIVEROO", "UBER_EATS"], [0.40, 0.32, 0.28])[0]
                ts = order_time(rng, day)
                if channel == "IN_STORE":
                    otype = "STANDARD"
                    fulfilment = rng.choice(["DINE_IN", "TAKEAWAY"])
                else:
                    fulfilment = "DELIVERY"
                    otype = rng.choices(["STANDARD", "PROMO", "BUNDLE"], [0.68, 0.20, 0.12])[0]
                counters[(store_id, day)] += 1
                orders.append({
                    "seq": seq,
                    "store_id": store_id,
                    "channel": channel,
                    "fulfilment": fulfilment,
                    "ts": ts,
                    "order_type": otype,
                    "gross": basket(rng, mult),
                    "status": "COMPLETED",
                    "ext": None,
                })
        day += timedelta(days=1)

    orders.sort(key=lambda o: (o["ts"], o["store_id"], o["seq"]))

    # external platform order ids
    for o in orders:
        if o["channel"] == "DELIVEROO":
            o["ext"] = f"DLV-{rng.randrange(16**8):08X}"
        elif o["channel"] == "UBER_EATS":
            h = f"{rng.randrange(16**12):012X}".lower()
            o["ext"] = f"{h[:8]}-{h[8:12]}-{rng.randrange(16**4):04x}-{rng.randrange(16**4):04x}-{rng.randrange(16**12):012x}"
    # ensure uniqueness of external ids
    seen = set()
    for o in orders:
        while o["ext"] is not None and o["ext"] in seen:
            o["ext"] = o["ext"][:-1] + rng.choice("0123456789abcdef")
        if o["ext"]:
            seen.add(o["ext"])

    manifest: list[dict] = []

    def log(kind, o=None, **kw):
        rec = {"anomaly_type": kind, "store_id": "", "channel": "", "external_order_id": "", "reference": "", "amount_gbp": ""}
        if o is not None:
            rec.update(store_id=o["store_id"], channel=o["channel"], external_order_id=o["ext"] or "")
        rec.update(kw)
        manifest.append(rec)

    # ---- cancellations on platform side (full cancel, commission not charged)
    for o in orders:
        if o["channel"] != "IN_STORE" and rng.random() < 0.018:
            o["status"] = "CANCELLED"
        elif o["channel"] == "IN_STORE" and rng.random() < 0.008:
            o["status"] = "CANCELLED"

    # ---- (e) refunds
    for o in orders:
        if o["channel"] == "IN_STORE" or o["status"] == "CANCELLED":
            o["platform_refund"] = 0.0
            o["pos_refund"] = 0.0
            o["refund_reason"] = ""
            continue
        p = 0.045
        if rng.random() < p:
            share = rng.uniform(0.15, 0.6)
            refund = r2(o["gross"] * (1 + MARKUP[o["channel"]]) * share)
            o["platform_refund"] = refund
            o["refund_reason"] = rng.choice(["MISSING_ITEM", "INCORRECT_ITEM", "LATE_DELIVERY", "FOOD_QUALITY"])
            if rng.random() < 0.62:
                # asymmetry: POS never records the refund
                o["pos_refund"] = 0.0
                o["asym"] = True
            else:
                o["pos_refund"] = r2(refund / (1 + MARKUP[o["channel"]]))  # POS refunds at base price
                o["asym"] = False
        else:
            o["platform_refund"] = 0.0
            o["pos_refund"] = 0.0
            o["refund_reason"] = ""
            o["asym"] = False

    # ---- (c) missing POS syncs during outage windows
    def in_outage(o) -> bool:
        return any(o["store_id"] == s and a <= o["ts"] <= b for s, a, b in OUTAGES)

    for o in orders:
        o["missing_pos"] = o["channel"] != "IN_STORE" and in_outage(o)

    # ---- (d) duplicate POS webhook entries
    for o in orders:
        o["dup"] = (o["channel"] != "IN_STORE" and not o["missing_pos"] and o["status"] == "COMPLETED"
                    and rng.random() < 0.006)

    # ---- (a) commission overcharge: promo/bundle billed at the STANDARD tier
    for o in orders:
        o["overcharge"] = (o["channel"] != "IN_STORE" and o["status"] == "COMPLETED"
                           and o["order_type"] in ("PROMO", "BUNDLE") and rng.random() < 0.17)

    # ---- (f) VAT gross-vs-net drift: commission charged on VAT-exclusive base while the
    # contract defines commission on the VAT-inclusive menu price (undercharge, in the
    # restaurant's favour) — plus a few markup misconfigurations.
    for o in orders:
        o["vat_drift"] = (o["channel"] != "IN_STORE" and o["status"] == "COMPLETED"
                          and not o["overcharge"] and rng.random() < 0.012)
        o["markup_drift"] = (o["channel"] != "IN_STORE" and o["status"] == "COMPLETED"
                             and not o["vat_drift"] and rng.random() < 0.008)

    # ---- (b) midnight cutoff: platform business day rolls at 00:00, POS at 02:00? No:
    # The POS trading day ends at 23:59, while the platform assigns orders placed
    # 23:30-23:59 to the next business date (Day T+1).
    # ------------------------------------------------------------- POS ledger
    pos_rows = []
    pos_seq = defaultdict(int)
    ticket = 1000
    events = []
    for o in orders:
        events.append((o["ts"], 0, o))
    # duplicates arrive 20-240 seconds later
    for o in orders:
        if o["dup"]:
            events.append((o["ts"] + timedelta(seconds=rng.randint(20, 240)), 1, o))
    events.sort(key=lambda e: (e[0], e[1], e[2]["seq"]))
    for ts, is_dup, o in events:
        if o["missing_pos"]:
            continue
        ticket += 1
        gross = o["gross"]
        refund = o["pos_refund"] if not is_dup or rng.random() < 0.5 else o["pos_refund"]
        status = o["status"]
        if o["channel"] == "IN_STORE" and status == "COMPLETED" and rng.random() < 0.01:
            refund = r2(gross * rng.uniform(0.2, 1.0))
        net = 0.0 if status == "CANCELLED" else r2(gross - refund)
        pay = {"IN_STORE": rng.choice(["CARD", "CARD", "CASH", "CONTACTLESS"]),
               "DELIVEROO": "DELIVEROO", "UBER_EATS": "UBER_EATS"}[o["channel"]]
        pos_rows.append({
            "pos_transaction_id": f"POS-{o['store_id']}-{ticket:06d}",
            "store_id": o["store_id"],
            "channel": o["channel"],
            "fulfilment_type": o["fulfilment"],
            "external_order_id": o["ext"] or "",
            "order_timestamp": fmt_ts(ts),
            "business_date": ts.date().isoformat(),
            "order_type": o["order_type"],
            "order_status": status,
            "gross_amount_gbp": f"{gross:.2f}",
            "discount_gbp": "0.00",
            "refund_amount_gbp": f"{(0.0 if status == 'CANCELLED' else refund):.2f}",
            "vat_amount_gbp": f"{r2(net * VAT / (1 + VAT)):.2f}",
            "net_sales_gbp": f"{net:.2f}",
            "payment_method": pay,
        })
        if is_dup:
            o["dup_pos_id"] = pos_rows[-1]["pos_transaction_id"]

    # DQ defects: a handful of rows with data-entry problems
    in_store_idx = [i for i, r in enumerate(pos_rows) if r["channel"] == "IN_STORE"]
    for i in rng.sample(in_store_idx, 5):
        pos_rows[i]["gross_amount_gbp"] = ""
        pos_rows[i]["net_sales_gbp"] = ""
        pos_rows[i]["vat_amount_gbp"] = ""
        log("DQ_POS_MISSING_AMOUNT", reference=pos_rows[i]["pos_transaction_id"], store_id=pos_rows[i]["store_id"], channel="IN_STORE")
    ts_idx = [i for i, r in enumerate(pos_rows) if r["channel"] == "IN_STORE"]
    for i in rng.sample(ts_idx, 4):
        d = datetime.strptime(pos_rows[i]["order_timestamp"], "%Y-%m-%d %H:%M:%S")
        pos_rows[i]["order_timestamp"] = d.strftime("%d/%m/%Y %H:%M")  # till export locale drift
        log("DQ_POS_TIMESTAMP_FORMAT", reference=pos_rows[i]["pos_transaction_id"], store_id=pos_rows[i]["store_id"], channel="IN_STORE")
    for i in rng.sample(in_store_idx, 3):
        pos_rows[i]["channel"] = "instore"
        log("DQ_POS_CHANNEL_FORMAT", reference=pos_rows[i]["pos_transaction_id"], store_id=pos_rows[i]["store_id"], channel="IN_STORE")

    # ------------------------------------------------------ platform statements
    dlv_rows, ube_rows = [], []
    batch_lines = defaultdict(list)  # batch_id -> list of net payouts
    batch_meta = {}
    line_no = {"DELIVEROO": 0, "UBER_EATS": 0}
    for o in orders:
        if o["channel"] == "IN_STORE":
            continue
        ch = o["channel"]
        markup = MARKUP[ch]
        item = r2(o["gross"] * (1 + markup))
        if o["markup_drift"]:
            item = o["gross"]  # platform listed the POS base price (markup not applied)
        contract_rate = CONTRACT[(ch, o["order_type"])]
        billed_rate = STD_RATE[ch] if o["overcharge"] else contract_rate
        if o["status"] == "CANCELLED":
            commission = 0.0
            refund = item
            reason = "CANCELLED_ORDER"
            net = 0.0
            billed_rate_out = 0.0
        else:
            base = r2(item / (1 + VAT)) if o["vat_drift"] else item
            commission = r2(base * billed_rate)
            refund = o["platform_refund"]
            reason = o["refund_reason"]
            net = r2(item - commission - refund)
            billed_rate_out = billed_rate
        pts = o["ts"]
        biz = pts.date()
        if pts.hour == 23 and pts.minute >= 30:
            biz = biz + timedelta(days=1)
            o["midnight"] = True
        else:
            o["midnight"] = False
        # platform payout week: Monday-Sunday by platform business date; last days of June
        # roll into the first July payout.
        week_start = biz - timedelta(days=biz.weekday())
        week_end = week_start + timedelta(days=6)
        batch_id = f"{'DLV' if ch == 'DELIVEROO' else 'UBE'}-{o['store_id']}-{week_start.strftime('%Y%m%d')}"
        batch_meta[batch_id] = (ch, o["store_id"], week_start, week_end)
        batch_lines[batch_id].append(net)
        line_no[ch] += 1
        if ch == "DELIVEROO":
            dlv_rows.append({
                "settlement_line_id": f"DS{line_no[ch]:06d}",
                "deliveroo_order_id": o["ext"],
                "restaurant_id": o["store_id"],
                "order_placed_at": fmt_ts(pts),
                "business_date": biz.isoformat(),
                "order_type": o["order_type"],
                "activity": "CANCELLED" if o["status"] == "CANCELLED" else ("REFUND" if refund > 0 else "DELIVERY"),
                "gross_item_value_gbp": f"{item:.2f}",
                "commission_rate_billed": f"{billed_rate_out:.4f}",
                "commission_gbp": f"{commission:.2f}",
                "refund_gbp": f"{refund:.2f}",
                "refund_reason": reason if refund > 0 else "",
                "net_payout_gbp": f"{net:.2f}",
                "payout_batch_id": batch_id,
            })
        else:
            ube_rows.append({
                "payout_line_id": f"UP{line_no[ch]:06d}",
                "workflow_id": o["ext"],
                "store_id": o["store_id"],
                "order_time": fmt_ts(pts),
                "payout_business_date": biz.isoformat(),
                "promotion_flag": o["order_type"],
                "order_status": "Cancelled" if o["status"] == "CANCELLED" else "Completed",
                "sales_incl_vat_gbp": f"{item:.2f}",
                "marketplace_fee_rate": f"{billed_rate_out:.4f}",
                "marketplace_fee_gbp": f"{commission:.2f}",
                "refunds_gbp": f"{refund:.2f}",
                "issue_type": reason if refund > 0 else "",
                "payout_gbp": f"{net:.2f}",
                "payout_reference": batch_id,
            })

    # DQ defect: duplicated platform statement line (statement export duplicated a row)
    for rows, key in ((dlv_rows, "settlement_line_id"), (ube_rows, "payout_line_id")):
        i = rng.randrange(len(rows))
        dup = dict(rows[i])
        rows.insert(i + 1, dup)
        log("DQ_PLATFORM_DUPLICATE_LINE", reference=dup[key], channel="DELIVEROO" if key == "settlement_line_id" else "UBER_EATS")

    # ------------------------------------------------------------ bank deposits
    bank_rows = []
    dep = 0
    short_candidates = []
    for batch_id in sorted(batch_meta, key=lambda b: (batch_meta[b][3], b)):
        ch, store_id, ws, we = batch_meta[batch_id]
        total = r2(sum(batch_lines[batch_id]))
        _wd, lag, narrative = PAYOUT_TERMS[ch]
        expected = we + timedelta(days=lag)
        roll = rng.random()
        actual = expected
        if roll < 0.10:
            actual = expected + timedelta(days=rng.randint(2, 6))  # settlement lag
        short = 0.0
        if rng.random() < 0.07 and we <= date(2026, 6, 21):
            short = r2(rng.uniform(8, 95))
        amount = r2(total - short)
        dep += 1
        bank_rows.append({
            "bank_txn_id": f"BNK{dep:05d}",
            "deposit_date": actual.isoformat(),
            "description": f"{narrative} {store_id} {batch_id}",
            "payout_batch_id": batch_id,
            "platform": ch,
            "store_id": store_id,
            "amount_gbp": f"{amount:.2f}",
            "_short": short,
            "_lag": (actual - expected).days,
            "_period_end": we,
        })
        if short > 0:
            log("BANK_SHORT_PAY", store_id=store_id, channel=ch, reference=batch_id, amount_gbp=f"{short:.2f}")
        if actual > expected:
            log("BANK_SETTLEMENT_LAG", store_id=store_id, channel=ch, reference=batch_id, amount_gbp=f"{(actual - expected).days}")
    # one payout split into two bank credits (partial credit + remainder next day)
    split_pool = [b for b in bank_rows if b["_short"] == 0 and b["_period_end"] < date(2026, 6, 15)]
    sb = rng.choice(split_pool)
    part = r2(float(sb["amount_gbp"]) * 0.4)
    rest = r2(float(sb["amount_gbp"]) - part)
    dep += 1
    extra = dict(sb)
    extra["bank_txn_id"] = f"BNK{dep:05d}"
    extra["amount_gbp"] = f"{rest:.2f}"
    extra["deposit_date"] = (date.fromisoformat(sb["deposit_date"]) + timedelta(days=1)).isoformat()
    sb["amount_gbp"] = f"{part:.2f}"
    bank_rows.append(extra)
    log("BANK_SPLIT_DEPOSIT", store_id=sb["store_id"], channel=sb["platform"], reference=sb["payout_batch_id"])
    bank_rows.sort(key=lambda b: (b["deposit_date"], b["bank_txn_id"]))

    # ----------------------------------------------------------- manifest
    for o in orders:
        if o["channel"] == "IN_STORE":
            continue
        if o["missing_pos"]:
            log("MISSING_POS_SYNC", o, amount_gbp=f"{o['gross']:.2f}")
        if o["dup"]:
            log("DUPLICATE_POS_ENTRY", o, reference=o.get("dup_pos_id", ""))
        if o.get("asym"):
            log("REFUND_ASYMMETRY", o, amount_gbp=f"{o['platform_refund']:.2f}")
        if o["overcharge"]:
            log("COMMISSION_OVERCHARGE", o)
        if o["vat_drift"]:
            log("VAT_BASE_DRIFT", o)
        if o["markup_drift"]:
            log("MARKUP_NOT_APPLIED", o)
        if o["midnight"]:
            log("MIDNIGHT_CUTOFF", o)

    for b in bank_rows:
        for k in ("_short", "_lag", "_period_end"):
            b.pop(k)

    stores = [dict(store_id=s, store_name=n, city=c, region=r, opened_date=o, pos_system="Cloud POS (webhook integration)")
              for s, n, c, r, o, _b, _m in STORES]
    rates = [dict(platform=p, commission_tier=t, order_type=ot, commission_rate=f"{cr:.4f}",
                  menu_markup_rate=f"{mk:.4f}", commission_basis="VAT_INCLUSIVE_PLATFORM_MENU_PRICE",
                  payout_frequency="WEEKLY", payout_lag_days=PAYOUT_TERMS[p][1],
                  effective_from=ef, effective_to=et)
             for p, t, ot, cr, mk, ef, et in RATE_CARD]
    manifest.sort(key=lambda m: (m["anomaly_type"], m["store_id"], m["external_order_id"], m["reference"]))
    return {
        "store_master.csv": stores,
        "contract_rate_card.csv": rates,
        "pos_orders.csv": pos_rows,
        "deliveroo_settlements.csv": dlv_rows,
        "ubereats_payouts.csv": ube_rows,
        "bank_deposits.csv": bank_rows,
        "injected_anomalies.csv": manifest,
        "_orders": orders,
    }


def write_csv(path: Path, rows: list[dict]) -> None:
    with path.open("w", newline="", encoding="utf-8") as fh:
        w = csv.DictWriter(fh, fieldnames=list(rows[0].keys()), lineterminator="\n")
        w.writeheader()
        w.writerows(rows)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out-dir", type=Path, default=REPO_ROOT / "data" / "raw")
    ap.add_argument("--seed", type=int, default=SEED)
    args = ap.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    data = generate(args.seed)
    orders = data.pop("_orders")
    for name, rows in data.items():
        write_csv(args.out_dir / name, rows)
        print(f"  wrote {name}: {len(rows):,} rows")
    print(f"  underlying orders simulated: {len(orders):,} (seed={args.seed})")


if __name__ == "__main__":
    main()
