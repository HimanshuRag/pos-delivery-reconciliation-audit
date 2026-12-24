# Multi-Channel POS, Deliveroo & Uber Eats — Data-Quality & Revenue Reconciliation

**Business Analyst portfolio project by Himanshu Raghav** · [GitHub: HimanshuRag](https://github.com/HimanshuRag)

An end-to-end **ETL, data quality, financial reconciliation and process improvement** case study for a four-store restaurant group selling through its POS and two delivery marketplaces. A reproducible **Python → SQLite → SQL** pipeline stages six source extracts, runs a 25-rule data-quality catalogue, performs a **three-way match (POS ↔ Deliveroo / Uber Eats ↔ bank)**, audits billed commission against the contract rate card, quantifies leakage and books discrepancies, and turns the findings into a dispute-recovery SOP and an automated exception-routing design.

> ### ⚠️ Synthetic data disclosure
> **All transaction ledgers in this repository are realistic synthetic data.** They are generated deterministically with a fixed seed (`20260101`) by [`scripts/generate_synthetic_data.py`](scripts/generate_synthetic_data.py), because matched proprietary POS + Deliveroo + Uber Eats + bank settlement ledgers are not publicly available. The restaurant group, contract rates, orders and anomalies are fictitious. `data/raw/injected_anomalies.csv` records every injected anomaly so detection can be validated.

**Skills demonstrated:** SQL (CTEs, window functions, anti-joins, conditional aggregation) · Python / Pandas · ETL and staging design · Data-quality rule catalogues · Three-way financial reconciliation · Contract compliance audit · Root-cause analysis · SOP and workflow design (Mermaid) · Business case / ROI

---

## Executive summary — key findings

| # | Finding | Evidence |
|---|---|---|
| 1 | **8,285 platform orders** (Deliveroo 4,366, Uber Eats 3,919) from 13,841 orders across 4 stores, Jan–Jun 2026. Platform net payout **£148,738.61**; bank credits received **£148,421.92**. | kpi_executive_summary.csv |
| 2 | **Auto-match rate 86.10%** (7,133 orders). Including timing-only differences, 89.99% of orders agree in value. Exception rate 13.90% (1,152 orders), of which 323 are midnight cut-off timing differences. | kpi_executive_summary.csv, recon_exception_summary.csv |
| 3 | **Recoverable dispute value £958.41** (0.644% of platform net payout): commission overcharge **£512.11**, bank short-pay **£316.69**, price/markup drift **£129.61**. | leakage_by_exception_type.csv |
| 4 | **Commission overcharges hit only promo and bundle orders**: all 422 overcharged orders were billed at the 30% standard tier instead of the contracted 25–27% tier. | commission_rate_mismatch_detail.csv |
| 5 | **POS delivery revenue is overstated by £3,075.28**: refund asymmetry £1,882.57 (225 orders) + duplicate POS webhook entries £1,192.71 (53 orders). | leakage_by_exception_type.csv |
| 6 | **21 platform orders never reached the POS**, clustered in four outage windows; £362.77 of completed-order net payout is unrecorded in the POS. | dq_rule_results.csv, root_cause_summary.csv |
| 7 | **Uber Eats carries more recoverable leakage (£549.74) than Deliveroo (£408.67)**, mainly from bank short-pays (£237.16 vs £79.53). Canary Wharf is the weakest store (DQ score 96.45; £376.03 recoverable). | leakage_channel_summary.csv, store_dq_scorecard.csv |
| 8 | Automating the reconciliation is estimated to pay back in about **3.9 months**, driven mainly by analyst time saved (assumption-based; see docs). | docs/ba_remediation_and_sop.md |

---

## 1. Pipeline architecture

```mermaid
flowchart LR
    G[scripts/generate_synthetic_data.py<br/>seed 20260101] --> R[(data/raw/*.csv<br/>6 source extracts)]
    R --> L[src/run_reconciliation.py<br/>load as TEXT]
    L --> DB[(SQLite<br/>../_raw/pos-reconciliation/)]
    DB --> S1[sql/01 staging and DQ checks]
    S1 --> S2[sql/02 three-way reconciliation]
    S2 --> S3[sql/03 leakage and root cause]
    S3 --> S4[sql/04 SLA and recovery KPIs]
    S4 --> T[outputs/tables/*.csv]
    S4 --> C[outputs/charts/*.png and *.svg]
```

## 2. Data quality

25 rules cover completeness, uniqueness, validity, consistency, range and referential integrity across POS, platform, bank and cross-source checks. Failed critical rows are quarantined (5 POS rows without a gross amount, 2 duplicated platform statement lines); repairable format issues (channel code `instore`, UK-locale timestamps) are standardised in staging.

| Source | Rules executed | Rules failed | Failed records | Weighted DQ score |
|---|---:|---:|---:|---:|
| BANK | 5 | 0 | 0 | 100.00 |
| PLATFORM | 7 | 1 | 2 | 100.00 |
| POS | 11 | 4 | 65 | 99.93 |
| CROSS_SOURCE | 2 | 1 | 21 | 99.85 |

Source: outputs/tables/dq_source_scorecard.csv. Rule catalogue with owners and SQL definitions: [docs/data_quality_rules_and_kpi_dictionary.md](docs/data_quality_rules_and_kpi_dictionary.md).

## 3. Three-way reconciliation

Leg 1 matches POS to platform orders on `external_order_id` and rebuilds the expected payout from the POS base price, the contracted delivery markup and the contracted commission tier. Leg 2 matches platform payout batches to bank credits on `payout_batch_id`.

| Primary exception | Orders | % of platform orders | Platform net payout (£) | Payout variance (£) |
|---|---:|---:|---:|---:|
| MATCHED | 7,133 | 86.10 | 129,526.53 | -1.04 |
| COMMISSION_OVERCHARGE | 401 | 4.84 | 7,595.01 | 489.94 |
| TIMING_MIDNIGHT_CUTOFF | 323 | 3.90 | 5,865.01 | -0.08 |
| REFUND_ASYMMETRY | 224 | 2.70 | 2,007.02 | 30.02 |
| VAT_BASE_DRIFT | 76 | 0.92 | 1,599.57 | -103.83 |
| PRICE_MARKUP_DRIFT | 54 | 0.65 | 835.08 | 116.66 |
| DUPLICATE_POS_ENTRY | 53 | 0.64 | 947.62 | 3.78 |
| MISSING_POS_SYNC | 21 | 0.25 | 362.77 | 0.00 |

Source: outputs/tables/recon_exception_summary.csv. Each order gets one primary exception by priority; financial values use independent flags, so e.g. 422 orders carry a commission overcharge even though 401 have it as primary exception.

| Tolerance band | Orders | % of platform orders |
|---|---:|---:|
| WITHIN_TOLERANCE (≤ £0.05) | 7,708 | 93.04 |
| MINOR_VARIANCE (≤ £0.50) | 17 | 0.21 |
| MATERIAL_VARIANCE (> £0.50) | 539 | 6.51 |
| NOT_COMPARABLE (missing in POS) | 21 | 0.25 |

Source: outputs/tables/recon_tolerance_summary.csv.

| Batch status (platform ↔ bank) | Payout batches | Platform net payout (£) | Bank received (£) | Variance (£) |
|---|---:|---:|---:|---:|
| MATCHED | 192 | 130,696.11 | 130,696.11 | 0.00 |
| SETTLEMENT_LAG | 15 | 12,266.38 | 12,266.38 | 0.00 |
| BANK_SHORT_PAY | 8 | 5,457.77 | 5,141.08 | 316.69 |
| MATCHED_SPLIT_DEPOSIT | 1 | 318.35 | 318.35 | 0.00 |

Source: outputs/tables/recon_bank_summary.csv. Bank settlement timeliness: 92.13%.

| Bridge step | Amount (£) |
|---|---:|
| Expected net payout (POS x contract) | 148,911.29 |
| Commission overcharge | -512.11 |
| Price / markup drift | -129.61 |
| VAT base drift (favourable) | +103.78 |
| Rounding residual | +2.49 |
| Platform net payout (POS-matched orders) | 148,375.84 |
| Orders missing from POS | +362.77 |
| Platform statement net payout | 148,738.61 |
| Bank short-pay | -316.69 |
| Bank credits received | 148,421.92 |

Source: outputs/tables/reconciliation_waterfall.csv.

![Reconciliation waterfall bridge](outputs/charts/01_reconciliation_waterfall_bridge.svg)

## 4. Leakage and root cause

| Effect | Class | Records | Value (£) | Average (£) |
|---|---|---:|---:|---:|
| COMMISSION_OVERCHARGE | Recoverable leakage | 422 | 512.11 | 1.21 |
| BANK_SHORT_PAY | Recoverable leakage | 8 | 316.69 | 39.59 |
| PRICE_MARKUP_DRIFT | Recoverable leakage | 61 | 129.61 | 2.12 |
| REFUND_ASYMMETRY | Books discrepancy | 225 | 1,882.57 | 8.37 |
| DUPLICATE_POS_ENTRY | Books discrepancy | 53 | 1,192.71 | 22.50 |
| MISSING_POS_SYNC | Unrecorded sales | 20 | 362.77 | 18.14 |
| VAT_BASE_DRIFT | Favourable variance | 76 | 103.78 | 1.37 |

Source: outputs/tables/leakage_by_exception_type.csv.

| Channel | Platform orders | Commission overcharge (£) | Price / markup drift (£) | Bank short-pay (£) | Recoverable leakage (£) |
|---|---:|---:|---:|---:|---:|
| Deliveroo | 4,366 | 241.57 | 87.57 | 79.53 | 408.67 |
| Uber Eats | 3,919 | 270.54 | 42.04 | 237.16 | 549.74 |

Source: outputs/tables/leakage_channel_summary.csv.

![Exception leakage by channel](outputs/charts/02_exception_leakage_by_channel.svg)

### Contract vs billed commission audit

| Platform | Order type | Contract rate | Completed orders | Overcharged orders | Overcharge (£) | Overcharge incidence |
|---|---|---:|---:|---:|---:|---:|
| Deliveroo | BUNDLE | 27% | 506 | 67 | 59.96 | 13.24% |
| Deliveroo | PROMO | 25% | 841 | 131 | 181.61 | 15.58% |
| Deliveroo | STANDARD | 30% | 2,949 | 0 | 0.00 | 0.00% |
| Uber Eats | BUNDLE | 26% | 469 | 83 | 87.04 | 17.70% |
| Uber Eats | PROMO | 25% | 769 | 141 | 183.50 | 18.34% |
| Uber Eats | STANDARD | 30% | 2,625 | 0 | 0.00 | 0.00% |

Source: outputs/tables/commission_contract_audit.csv. Every overcharged order was billed at exactly 30% (commission_rate_mismatch_detail.csv).

## 5. Store DQ scorecard and monthly trend

| Store | Platform orders | Exception rate | Completeness | Uniqueness | Accuracy | Refund integrity | Timeliness | Overall DQ score | Recoverable leakage (£) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Soho | 2,602 | 13.41% | 99.77 | 99.31 | 93.04 | 97.81 | 96.04 | 96.83 | 256.62 |
| Canary Wharf | 2,105 | 14.96% | 99.71 | 99.05 | 92.68 | 96.91 | 95.53 | 96.45 | 376.03 |
| Shoreditch | 1,890 | 13.86% | 99.89 | 99.68 | 94.13 | 96.77 | 94.71 | 96.89 | 152.67 |
| Manchester | 1,688 | 13.39% | 99.59 | 99.47 | 93.31 | 97.51 | 95.91 | 96.82 | 173.09 |

Source: outputs/tables/store_dq_scorecard.csv.

![Store DQ scorecard heatmap](outputs/charts/03_store_dq_scorecard_heatmap.svg)

| Month | Platform orders | Auto-match rate | Exception rate | Commission overcharge (£) | Price / markup drift (£) | Bank short-pay (£) | Recoverable leakage (£) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 2026-01 | 1,441 | 86.26% | 13.74% | 106.27 | 23.46 | 119.63 | 249.36 |
| 2026-02 | 1,238 | 85.78% | 14.22% | 86.40 | 32.54 | 104.36 | 223.30 |
| 2026-03 | 1,414 | 86.21% | 13.79% | 93.08 | 7.27 | 0.00 | 100.35 |
| 2026-04 | 1,400 | 87.57% | 12.43% | 62.81 | 24.30 | 22.14 | 109.25 |
| 2026-05 | 1,483 | 86.78% | 13.22% | 76.13 | 18.14 | 29.64 | 123.91 |
| 2026-06 | 1,309 | 83.73% | 16.27% | 87.42 | 23.90 | 40.92 | 152.24 |

Source: outputs/tables/monthly_variance_trend.csv. Recoverable leakage fell after February but rose again in May and June, and June had the lowest auto-match rate (83.73%).

![Monthly variance and recovery trend](outputs/charts/04_monthly_variance_and_recovery_trend.svg)

## 6. Recommendations

Full detail, SOP and workflow: [docs/ba_remediation_and_sop.md](docs/ba_remediation_and_sop.md).

1. **Dispute commission overcharges weekly** with a contract-rate audit on every statement line (promo/bundle billed at the standard tier).
2. **Match bank credits to payout batches within 2 working days** of the expected deposit and claim short-pays; Canary Wharf and Uber Eats first.
3. **Write platform refunds back to the POS** and add an idempotency key on `external_order_id` to stop duplicate webhook entries.
4. **Alert on integration outages and replay missed orders**, with a daily platform-to-POS completeness check.
5. **Reconcile on order timestamp, not business date**, so midnight cut-off differences auto-clear.
6. **Automate exception routing** with ETL matching plus Power Automate approvals and tasks (estimated payback ≈ 3.9 months, assumption-based).

## 7. Quick start

```bash
git clone <repository-url> pos-delivery-reconciliation-audit
cd pos-delivery-reconciliation-audit
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

python src/run_reconciliation.py               # uses committed raw CSVs
python src/run_reconciliation.py --regenerate  # rebuild raw CSVs from the fixed seed
```

The SQLite database is written to `../_raw/pos-reconciliation/pos_reconciliation.db` (outside the repository); override with `--db`.

## 8. Folder structure

```
pos-delivery-reconciliation-audit/
├── README.md
├── LICENSE
├── requirements.txt
├── data/raw/                  # synthetic source extracts + injected anomaly manifest
├── scripts/
│   └── generate_synthetic_data.py
├── sql/
│   ├── 01_staging_and_dq_checks.sql
│   ├── 02_three_way_reconciliation.sql
│   ├── 03_leakage_and_root_cause.sql
│   └── 04_sla_and_recovery_kpis.sql
├── src/
│   └── run_reconciliation.py
├── docs/
│   ├── data_quality_rules_and_kpi_dictionary.md
│   └── ba_remediation_and_sop.md
└── outputs/
    ├── tables/                # 22 summary CSVs
    └── charts/                # 4 charts, PNG + SVG
```

## License

MIT — see [LICENSE](LICENSE). Synthetic data only; no proprietary or personal data is included.
