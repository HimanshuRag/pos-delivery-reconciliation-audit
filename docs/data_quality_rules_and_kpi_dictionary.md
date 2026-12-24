# Data Quality Rules and KPI Dictionary

> **Synthetic data disclosure.** All transaction ledgers used in this project (POS, Deliveroo settlements, Uber Eats payouts and bank deposits) are **realistic synthetic data**, generated deterministically with a fixed seed (`SEED = 20260101`) by `scripts/generate_synthetic_data.py`. Matched proprietary POS + Deliveroo + Uber Eats + bank settlement ledgers are not publicly available. The restaurant group, contract terms and anomalies are fictitious; the four locations (Soho, Canary Wharf, Shoreditch, Manchester) are real districts used only as labels.

All figures below are produced by `src/run_reconciliation.py` and exported to `outputs/tables/`. Rule results: `dq_rule_results.csv`; KPI values: `kpi_executive_summary.csv`.

---

## 1. Source systems and grain

| Source | File | Grain | Key fields |
|---|---|---|---|
| Store master | `data/raw/store_master.csv` | One row per restaurant | `store_id` |
| Contract rate card | `data/raw/contract_rate_card.csv` | Platform x order type (commission tier) | `platform`, `order_type`, effective dates |
| POS ledger | `data/raw/pos_orders.csv` | One row per POS transaction (all channels) | `pos_transaction_id`; `external_order_id` links delivery orders |
| Deliveroo settlement | `data/raw/deliveroo_settlements.csv` | One line per Deliveroo order | `deliveroo_order_id`, `payout_batch_id` |
| Uber Eats payout | `data/raw/ubereats_payouts.csv` | One line per Uber Eats order | `workflow_id`, `payout_reference` |
| Bank statement | `data/raw/bank_deposits.csv` | One bank credit (a payout can arrive as two credits) | `bank_txn_id`, `payout_batch_id` |

Volumes loaded: 13,873 POS transactions, 4,367 Deliveroo lines, 3,920 Uber Eats lines, 217 bank credits. After removing 2 duplicated platform statement lines, 8,285 platform orders remain (Deliveroo 4,366; Uber Eats 3,919).

## 2. Contract terms used (synthetic rate card)

| Platform | Order type | Tier | Commission rate | Menu markup on POS base price | Payout lag after week end (Sunday) |
|---|---|---|---:|---:|---:|
| Deliveroo | STANDARD | STD | 30% | 15% | 2 days |
| Deliveroo | PROMO | PROMO | 25% | 15% | 2 days |
| Deliveroo | BUNDLE | BUNDLE | 27% | 15% | 2 days |
| Uber Eats | STANDARD | STD | 30% | 12% | 3 days |
| Uber Eats | PROMO | PROMO | 25% | 12% | 3 days |
| Uber Eats | BUNDLE | BUNDLE | 26% | 12% | 3 days |

Commission basis: VAT-inclusive platform menu price. Platform net payout = item gross − commission − refunds (cancelled orders pay £0).

## 3. Data-quality rule catalogue

Severity: **High** = blocks or distorts reconciliation (weight 3); **Medium** = needs cleansing but is repairable (weight 2); **Low** = informational (weight 1).

| Rule ID | Source | Dimension | Severity | Owner | Rule | SQL definition (summary) | Checked | Failed | Pass rate |
|---|---|---|---|---|---|---|---:|---:|---:|
| DQ-POS-01 | POS | Completeness | High | POS integration / IT | Gross amount populated | `gross_amount_gbp IS NULL` | 13,873 | 5 | 99.96% |
| DQ-POS-02 | POS | Completeness | High | POS integration / IT | Delivery transactions carry `external_order_id` | delivery channel and `external_order_id IS NULL` | 8,317 | 0 | 100.00% |
| DQ-POS-03 | POS | Uniqueness | High | POS integration / IT | `pos_transaction_id` unique | rows − distinct ids | 13,873 | 0 | 100.00% |
| DQ-POS-04 | POS | Uniqueness | High | POS integration / IT | Platform order rung once in POS | extra rows per `external_order_id` | 8,264 | 53 | 99.36% |
| DQ-POS-05 | POS | Validity | Medium | Store operations | Channel code exact | `channel_raw NOT IN (...)` (e.g. `instore`) | 13,873 | 3 | 99.98% |
| DQ-POS-06 | POS | Validity | Medium | POS integration / IT | Timestamp ISO `yyyy-mm-dd hh:mm:ss` | GLOB pattern; UK-locale values repaired | 13,873 | 4 | 99.97% |
| DQ-POS-07 | POS | Consistency | Medium | Finance systems | `business_date` = date of timestamp | comparison after repair | 13,873 | 0 | 100.00% |
| DQ-POS-08 | POS | Accuracy | High | Finance | Net sales = gross − discount − refund (0 if cancelled) | ±£0.01 | 13,868 | 0 | 100.00% |
| DQ-POS-09 | POS | Range | High | Finance | Non-negative amounts; refund ≤ gross | range test | 13,868 | 0 | 100.00% |
| DQ-POS-10 | POS | Referential integrity | High | Master data | `store_id` in store master | left join | 13,873 | 0 | 100.00% |
| DQ-POS-11 | POS | Range | Medium | Finance | Business date within 1 Jan – 30 Jun 2026 | range test | 13,873 | 0 | 100.00% |
| DQ-PLT-01 | Platform | Completeness | High | Finance | Order id, store, item value, net payout populated | null checks | 8,287 | 0 | 100.00% |
| DQ-PLT-02 | Platform | Uniqueness | High | Finance | Platform order appears once | rows − distinct platform orders | 8,287 | 2 | 99.98% |
| DQ-PLT-03 | Platform | Accuracy | High | Finance | Net = item gross − commission − refunds | ±£0.01 | 8,285 | 0 | 100.00% |
| DQ-PLT-04 | Platform | Referential integrity | High | Master data | Store exists | left join | 8,285 | 0 | 100.00% |
| DQ-PLT-05 | Platform | Referential integrity | Medium | Finance | Platform + order type maps to rate card | left join | 8,285 | 0 | 100.00% |
| DQ-PLT-06 | Platform | Validity | Medium | Finance | Billed rate between 0 and 50% | range test | 8,285 | 0 | 100.00% |
| DQ-PLT-07 | Platform | Consistency | Low | Finance systems | Platform business date = order date or +1 day | date difference in (0, 1) | 8,285 | 0 | 100.00% |
| DQ-BNK-01 | Bank | Completeness | High | Treasury | Batch id, date, amount populated | null checks | 217 | 0 | 100.00% |
| DQ-BNK-02 | Bank | Uniqueness | High | Treasury | `bank_txn_id` unique | rows − distinct ids | 217 | 0 | 100.00% |
| DQ-BNK-03 | Bank | Referential integrity | High | Treasury | Batch id exists on a platform statement | left join | 217 | 0 | 100.00% |
| DQ-BNK-04 | Bank | Range | High | Treasury | Credit amount > 0 | range test | 217 | 0 | 100.00% |
| DQ-BNK-05 | Bank | Validity | Medium | Treasury | Deposit date ISO | GLOB pattern | 217 | 0 | 100.00% |
| DQ-XSR-01 | Cross-source | Consistency | Medium | Finance | POS and platform order type agree | join on external id | 8,317 | 0 | 100.00% |
| DQ-XSR-02 | Cross-source | Completeness | High | POS integration / IT | Every platform order has a POS record | anti-join | 8,285 | 21 | 99.75% |

**Quarantine policy.** Rows failing DQ-POS-01 (5 POS rows with no gross amount) are excluded from reconciliation, and the 2 duplicate platform statement lines are removed before matching (7 quarantined records, `dq_quarantine.csv`). Format defects DQ-POS-05 and DQ-POS-06 are repaired in staging (`instore` → `IN_STORE`; UK-locale timestamps rebuilt from `business_date`) and still counted as failures.

**Source DQ score** = severity-weighted average of rule pass rates. Results (`dq_source_scorecard.csv`): BANK 100.00, PLATFORM 100.00 (99.996 before rounding), POS 99.93, CROSS_SOURCE 99.85.

## 4. Reconciliation rules

| Item | Definition |
|---|---|
| Match key, leg 1 | `platform + external_order_id` (POS ↔ platform), order level |
| Match key, leg 2 | `payout_batch_id` (platform ↔ bank), weekly payout batch per platform and store |
| Expected item gross | POS gross × (1 + contracted menu markup) |
| Expected commission | Expected item gross × contracted tier rate for the order type |
| Expected net payout | Expected item gross − expected commission − platform refunds; £0 for cancelled orders |
| Payout variance | Expected net payout − platform net payout (positive = platform paid less than expected) |
| Tolerance bands | Within tolerance: \|variance\| ≤ £0.05; minor: ≤ £0.50; material: > £0.50; not comparable: no POS record |
| Expected deposit date | Payout week end (Sunday) + contracted payout lag (Deliveroo 2 days, Uber Eats 3 days) |
| Bank variance | Platform batch net payout − bank credits for the batch |

### Exception classification (priority order, one primary exception per order)

| Priority | Primary exception | Detection rule | Financial treatment |
|---:|---|---|---|
| 1 | MISSING_POS_SYNC | Platform order with no POS record | Unrecorded sales (platform net payout) |
| 2 | DUPLICATE_POS_ENTRY | Same external order id on 2+ POS rows | POS overstatement (books discrepancy) |
| 3 | REFUND_ASYMMETRY | Platform partial refund not reflected in POS refund (beyond £0.05) | POS overstatement (books discrepancy) |
| 4 | COMMISSION_OVERCHARGE | Billed commission > commission at contracted tier by > £0.02 | Recoverable leakage |
| 5 | PRICE_MARKUP_DRIFT | Platform item gross differs from expected item gross by > £0.05 | Recoverable leakage |
| 6 | VAT_BASE_DRIFT | Billed commission < commission at contracted tier by > £0.02 | Favourable variance |
| 7 | TIMING_MIDNIGHT_CUTOFF | POS business date ≠ platform business date, values agree | Timing only, auto-clear |
| 8 | UNEXPLAINED_VARIANCE | Residual variance > £0.05 | Manual review (none found) |

Because classification is priority-based, the primary-exception counts in `recon_exception_summary.csv` are lower than the independent flag counts used for financial effects in `leakage_by_exception_type.csv` (for example 401 vs 422 commission-overcharge orders). Financial values always use the independent flags, so overlapping issues are not lost.

## 5. KPI dictionary

| KPI | Formula | Value | Source |
|---|---|---:|---|
| Auto-match rate | Orders with primary status MATCHED ÷ platform orders | 86.10% (7,133 of 8,285) | kpi_executive_summary.csv |
| Clean-value match rate | Orders MATCHED or timing-only ÷ platform orders | 89.99% | kpi_executive_summary.csv |
| Exception rate | Orders with any primary exception ÷ platform orders | 13.90% (1,152) | kpi_executive_summary.csv |
| Commission overcharge | Σ (billed commission − item gross × contracted rate) where positive > £0.02 | £512.11 (422 orders) | leakage_by_exception_type.csv |
| Price / markup drift | Σ [(expected − actual item gross) − commission difference at contract rate] | £129.61 (61 orders) | leakage_by_exception_type.csv |
| Bank short-pay | Σ (platform batch payout − bank credits) where positive > £0.05 | £316.69 (8 batches) | leakage_by_exception_type.csv |
| Recoverable dispute value | Commission overcharge + price/markup drift + bank short-pay | £958.41 | kpi_executive_summary.csv |
| Recoverable share of payout | Recoverable dispute value ÷ platform net payout | 0.644% | kpi_executive_summary.csv |
| Refund asymmetry | Σ (platform refund ÷ (1 + markup) − POS refund) | £1,882.57 (225 orders) | leakage_by_exception_type.csv |
| Duplicate POS overstatement | Σ (POS net sales across duplicate rows − canonical row) | £1,192.71 (53 orders) | leakage_by_exception_type.csv |
| Missing POS sync | Σ platform net payout of completed orders absent from POS | £362.77 (20 completed orders; 21 including 1 cancelled) | leakage_by_exception_type.csv |
| VAT base drift | Σ (commission at contract − billed commission) where undercharged | £103.78 (76 orders) | leakage_by_exception_type.csv |
| Bank settlement timeliness | Batches credited within 1 day of expected deposit ÷ payout batches | 92.13% | kpi_executive_summary.csv |
| Store DQ score | 25% completeness + 15% uniqueness + 30% accuracy + 15% refund integrity + 15% timeliness; each component = % of the store's platform orders free of that defect | 96.45 – 96.89 | store_dq_scorecard.csv |
