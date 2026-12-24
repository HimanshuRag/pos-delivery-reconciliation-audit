# BA Remediation Plan and Reconciliation SOP

> **Synthetic data disclosure.** All findings in this document are based on **realistic synthetic data** generated deterministically (fixed seed `20260101`) by `scripts/generate_synthetic_data.py`. Matched proprietary POS + Deliveroo + Uber Eats + bank settlement ledgers are not publicly available. Figures are illustrative of the method, not of any real restaurant group.

Period: 1 Jan – 30 Jun 2026 · Scope: 4 stores (Soho, Canary Wharf, Shoreditch, Manchester) · Currency: GBP

---

## 1. Root-cause findings

Source: `outputs/tables/root_cause_summary.csv`, `commission_rate_mismatch_detail.csv`, `leakage_channel_summary.csv`.

| # | Finding | Evidence | Root cause | Owner |
|---|---|---|---|---|
| 1 | **Commission overcharged on promo and bundle orders: £512.11 across 422 orders** | Every overcharged order was billed at the 30% STANDARD tier. Deliveroo PROMO 131 orders (£181.61), Deliveroo BUNDLE 67 (£59.96), Uber Eats PROMO 141 (£183.50), Uber Eats BUNDLE 83 (£87.04). No STANDARD order was overcharged. | Platform billing applies the standard tier when an order carries a promotion or bundle flag. | Platform account management / Finance |
| 2 | **Refund asymmetry: POS overstated by £1,882.57 on 225 orders** | Platform refunded missing items, incorrect items, late delivery or food quality; POS kept full gross revenue. | Refund decisions happen in the platform portal and are not written back to the POS. | Store operations / POS integration |
| 3 | **Duplicate POS webhook entries: POS overstated by £1,192.71 on 53 orders** | Same `external_order_id` rung twice, second entry 20–240 seconds later. | Webhook retries are not de-duplicated at POS ingestion. | POS integration / IT |
| 4 | **Missing POS syncs: £362.77 net payout unrecorded (20 completed orders, 21 including one cancellation)** | Clustered in four windows (Shoreditch 14 Feb, Soho 21 Mar, Manchester 9 May, Canary Wharf 13 Jun), consistent with integration outages. | Orders accepted on the platform tablet during an outage were never replayed to the POS. | POS integration / IT |
| 5 | **Bank short-pay: £316.69 across 8 payout batches** | Uber Eats 6 batches, Deliveroo 2 batches; 2 of the 8 were also credited late. Canary Wharf accounts for £202.67. | Batch credit lower than statement total; not detected because bank matching is manual and monthly. | Finance / Treasury |
| 6 | **Price / markup drift: £129.61 on 61 orders** | Platform item value equals the POS base price, i.e. the contracted delivery markup (15% Deliveroo, 12% Uber Eats) was not applied. | Menu sync published base prices for some items. | Menu / Aggregator operations |
| 7 | **VAT base drift: £103.78 favourable on 76 orders** | Commission calculated on the VAT-exclusive item value. | Platform fee calculation used net-of-VAT base. | Finance (monitor) |
| 8 | **Midnight cut-off: 366 orders dated Day T in POS and Day T+1 on the platform** | All placed 23:30–23:59; values agree within tolerance. | Different business-day cut-offs. | Finance systems |
| 9 | **Settlement lag: 15 batches credited late with the correct amount** (plus 2 late short-paid batches) | Bank settlement timeliness 92.13%. | Platform payout delays. | Platform finance |

**Interpretation.** Recoverable cash leakage is £958.41 (0.644% of the £148,738.61 platform net payout): commission overcharge £512.11 + bank short-pay £316.69 + price/markup drift £129.61. The larger distortions are accounting ones: refund asymmetry and duplicate POS entries overstate POS delivery revenue by £3,075.28 combined, which misleads channel-margin and store-performance reporting even though cash is unaffected.

By channel, Uber Eats has the higher recoverable leakage (£549.74 vs £408.67 for Deliveroo), driven by bank short-pays (£237.16 vs £79.53). By store, Canary Wharf has the highest recoverable leakage (£376.03) and the lowest overall DQ score (96.45).

## 2. Platform dispute recovery SOP

**Purpose.** Recover commission overcharges, markup drift and bank short-pays within platform dispute windows, with an auditable trail.

**Frequency.** Weekly, on the working day after each payout batch is due (Deliveroo: Tuesday; Uber Eats: Wednesday).

| Step | Activity | Owner | Input | Output | SLA |
|---:|---|---|---|---|---|
| 1 | Run `src/run_reconciliation.py` after statements and bank feed are loaded | Finance analyst | POS export, platform statements, bank CSV | `exception_register.csv`, `recon_bank_batch.csv` | Same day |
| 2 | Review DQ results; quarantine failures; confirm repaired format issues | Finance analyst | `dq_rule_results.csv` | DQ sign-off | Same day |
| 3 | Auto-clear timing items (midnight cut-off, settlement lag with correct amount) | System | Exception register | Cleared log | Automatic |
| 4 | Build dispute file for COMMISSION_OVERCHARGE and PRICE_MARKUP_DRIFT: order id, store, order type, contract tier and rate, billed rate, expected vs billed commission | Finance analyst | `exception_register.csv` | Dispute file per platform | 2 working days |
| 5 | Raise BANK_SHORT_PAY claims with batch id, statement total, bank credit and difference | Treasury | `recon_bank_batch.csv` | Short-pay claim | 2 working days after expected deposit |
| 6 | Submit disputes through the platform partner portal; log claim reference | Platform account manager | Dispute file | Claim log | Within platform dispute window |
| 7 | Route POS corrections (refund asymmetry, duplicates) and back-posting (missing sync) to store ops / IT | Finance analyst | Exception register | POS adjustment journal | 3 working days |
| 8 | Track recovery: claimed vs credited; escalate claims open > 30 days | Finance manager | Claim log, bank feed | Monthly recovery report | Monthly |
| 9 | Feed recurring root causes to IT / menu owners for preventive fixes | BA | Root-cause summary | Change requests | Monthly |

**Controls.**
- Tolerance: order-level differences ≤ £0.05 are treated as rounding and not disputed.
- Four-eyes check: dispute files above £250 per platform per month are approved by the finance manager.
- Evidence retention: exception register snapshot stored per payout cycle.
- Dispute-window assumption: claims are submitted within the cycle they are found; confirm each platform's contractual claim window before go-live.

## 3. Proposed automated exception-routing workflow (Power Automate / ETL)

```mermaid
flowchart TD
    A[Scheduled trigger: daily 06:00] --> B[ETL: ingest POS export, Deliveroo statement, Uber Eats payout, bank feed]
    B --> C{DQ checks pass critical rules?}
    C -- No --> C1[Quarantine failed rows and notify data owner]
    C1 --> C2[Repair known format issues: channel codes, timestamp locale]
    C -- Yes --> D[Stage and standardise sources in SQL]
    C2 --> D
    D --> E[Order-level match: POS vs platform on external_order_id]
    E --> F[Batch-level match: platform payout vs bank credits]
    F --> G{Classify exception}
    G -- Matched or timing only --> H[Auto-clear and log]
    G -- Commission overcharge or markup drift --> I[Add to platform dispute file]
    G -- Bank short-pay --> J[Create treasury claim task]
    G -- Refund asymmetry or duplicate POS --> K[Create POS correction task for store ops]
    G -- Missing POS sync --> L[Create back-posting task for IT and check outage log]
    G -- VAT base drift --> M[Log favourable variance for monitoring]
    I --> N[Approval: finance manager if dispute file > £250]
    J --> N
    N --> O[Submit claims and record references]
    K --> P[Post POS adjustments]
    L --> P
    O --> Q[Weekly recovery dashboard and KPI refresh]
    P --> Q
    H --> Q
    M --> Q
```

**Design notes.**
- Ingestion and matching run in the ETL / SQL layer (the SQL in this repository can be scheduled as-is on SQLite or ported to the warehouse).
- Power Automate handles human workflow: approvals, task assignment in Planner / Teams, reminders for claims older than 30 days, and posting the weekly summary.
- Idempotency: each exception is keyed by `platform + external_order_id + effect_type` (or `payout_batch_id`) so re-runs do not create duplicate tasks.
- Routing actions are already produced in `outputs/tables/exception_register.csv` (`routing_action` column).

## 4. Expected ROI (assumption-based estimate)

Observed six-month baseline (synthetic): recoverable dispute value **£958.41**, i.e. about **£1,916.82 per year** for four stores if the pattern continues.

| Item | Assumption | Annual value |
|---|---|---:|
| Recoverable leakage identified | £958.41 per half-year × 2 | £1,916.82 |
| Recovery rate after disputes | 80% of identified value recovered (assumption) | £1,533.46 |
| Manual reconciliation effort today | 6 hours per week × 52 × £25/hour loaded cost (assumption) | £7,800.00 |
| Effort after automation | 1.5 hours per week for exception review (assumption) | £1,950.00 |
| Analyst time saved | £7,800.00 − £1,950.00 | £5,850.00 |
| **Annual benefit** | Recovered cash + time saved | **£7,383.46** |
| Implementation (one-off) | ETL scheduling, Power Automate flows, testing, training: 60 hours × £40/hour (assumption) | £2,400.00 |
| **First-year net benefit** | £7,383.46 − £2,400.00 | **£4,983.46** |
| **Payback** | £2,400.00 ÷ (£7,383.46 / 12) | **≈ 3.9 months** |

Non-cash benefits: POS delivery revenue overstatement of £3,075.28 over six months (refund asymmetry £1,882.57 + duplicates £1,192.71) is corrected, improving channel-margin reporting; missing sales of £362.77 are back-posted; recurring platform billing errors become visible early enough to renegotiate or escalate.

The ROI is driven mainly by analyst time saved, because per-order commission errors are small (average £1.21). The business case should be re-estimated with real volumes, labour rates and platform claim windows.
