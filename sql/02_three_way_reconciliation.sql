-- =============================================================================
-- 02_three_way_reconciliation.sql
-- Multi-Channel POS, Deliveroo & Uber Eats Reconciliation (SYNTHETIC DATA)
--
-- Purpose : Three-way match of POS ledger vs platform settlement statements vs
--           bank credits.
--   Leg 1 (order level) : POS <-> Deliveroo / Uber Eats, keyed on external_order_id.
--           Expected platform economics are rebuilt from the POS base price and the
--           contract rate card:
--             expected_item_gross = POS gross x (1 + contracted menu markup)
--             expected_commission = expected_item_gross x contracted tier rate
--             expected_net_payout = expected_item_gross - expected_commission
--                                   - platform refunds (0 if cancelled)
--   Leg 2 (payout batch): platform statement totals <-> bank credits, keyed on
--           payout_batch_id. Weekly batches, expected deposit = week end (Sunday)
--           + contracted payout lag.
-- Tolerance bands (order level, on net payout):
--           MATCHED_WITHIN_TOLERANCE  |variance| <= GBP 0.05 (rounding)
--           MINOR_VARIANCE            |variance| <= GBP 0.50
--           MATERIAL_VARIANCE         |variance| >  GBP 0.50
-- Exception classification is priority-based: each order receives exactly one
-- primary_exception (see CASE order below), while independent flags are retained.
-- Depends on: 01_staging_and_dq_checks.sql
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. POS delivery records consolidated to one row per platform order
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS pos_delivery_consolidated;
CREATE TABLE pos_delivery_consolidated AS
WITH d AS (
    SELECT *,
           ROW_NUMBER() OVER (PARTITION BY channel, external_order_id
                              ORDER BY order_timestamp, pos_transaction_id) AS rn,
           COUNT(*)     OVER (PARTITION BY channel, external_order_id)       AS pos_row_count,
           SUM(net_sales_gbp) OVER (PARTITION BY channel, external_order_id) AS pos_net_sales_all_rows
    FROM stg_pos
    WHERE channel IN ('DELIVEROO', 'UBER_EATS')
      AND external_order_id IS NOT NULL
)
SELECT channel AS platform,
       external_order_id,
       pos_transaction_id        AS pos_transaction_id,
       store_id,
       order_timestamp           AS pos_order_timestamp,
       business_date             AS pos_business_date,
       order_type                AS pos_order_type,
       order_status              AS pos_order_status,
       gross_amount_gbp          AS pos_gross_gbp,
       refund_amount_gbp         AS pos_refund_gbp,
       net_sales_gbp             AS pos_net_sales_gbp,
       pos_row_count,
       ROUND(pos_net_sales_all_rows, 2) AS pos_net_sales_all_rows,
       CASE WHEN pos_row_count > 1 THEN 1 ELSE 0 END AS duplicate_pos_flag
FROM d
WHERE rn = 1;

-- -----------------------------------------------------------------------------
-- 2. Order-level POS <-> platform match with expected economics
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS recon_order_base;
CREATE TABLE recon_order_base AS
SELECT l.platform,
       l.external_order_id,
       l.store_id,
       s.store_name,
       l.order_placed_at,
       SUBSTR(l.order_placed_at, 1, 7)        AS order_month,
       l.platform_business_date,
       l.order_type,
       l.order_status                          AS platform_status,
       l.payout_batch_id,
       p.pos_transaction_id,
       p.pos_business_date,
       p.pos_order_timestamp,
       p.pos_gross_gbp,
       p.pos_refund_gbp,
       p.pos_net_sales_gbp,
       COALESCE(p.pos_row_count, 0)            AS pos_row_count,
       COALESCE(p.duplicate_pos_flag, 0)       AS duplicate_pos_flag,
       CASE WHEN p.external_order_id IS NULL THEN 1 ELSE 0 END AS missing_pos_flag,
       rc.commission_tier                      AS contract_tier,
       rc.commission_rate                      AS contract_commission_rate,
       rc.menu_markup_rate                     AS contract_markup_rate,
       std.commission_rate                     AS standard_tier_rate,
       l.item_gross_gbp                        AS platform_item_gross_gbp,
       l.commission_rate_billed,
       l.commission_gbp                        AS billed_commission_gbp,
       l.refund_gbp                            AS platform_refund_gbp,
       l.refund_reason,
       l.net_payout_gbp                        AS platform_net_payout_gbp,
       -- expected values (NULL when the POS record is missing)
       CASE WHEN p.external_order_id IS NOT NULL
            THEN ROUND(p.pos_gross_gbp * (1 + rc.menu_markup_rate), 2) END AS expected_item_gross_gbp,
       -- commission the platform should have charged on the item value it actually settled
       CASE WHEN l.order_status = 'CANCELLED' THEN 0.0
            ELSE ROUND(l.item_gross_gbp * rc.commission_rate, 2) END       AS commission_at_contract_rate_gbp
FROM stg_platform l
LEFT JOIN pos_delivery_consolidated p
       ON p.platform = l.platform AND p.external_order_id = l.external_order_id
LEFT JOIN stg_store s ON s.store_id = l.store_id
LEFT JOIN stg_rate_card rc
       ON rc.platform = l.platform AND rc.order_type = l.order_type
      AND SUBSTR(l.order_placed_at, 1, 10) BETWEEN rc.effective_from AND rc.effective_to
LEFT JOIN stg_rate_card std
       ON std.platform = l.platform AND std.order_type = 'STANDARD';

DROP TABLE IF EXISTS recon_order_calc;
CREATE TABLE recon_order_calc AS
SELECT b.*,
       CASE WHEN expected_item_gross_gbp IS NULL THEN NULL
            WHEN platform_status = 'CANCELLED' THEN 0.0
            ELSE ROUND(expected_item_gross_gbp * contract_commission_rate, 2) END AS expected_commission_gbp,
       CASE WHEN expected_item_gross_gbp IS NULL THEN NULL
            WHEN platform_status = 'CANCELLED' THEN 0.0
            ELSE ROUND(expected_item_gross_gbp - ROUND(expected_item_gross_gbp * contract_commission_rate, 2)
                       - platform_refund_gbp, 2) END                               AS expected_net_payout_gbp,
       -- timing: POS business date vs platform business date
       CASE WHEN pos_business_date IS NOT NULL AND pos_business_date <> platform_business_date
            THEN 1 ELSE 0 END                                                       AS timing_mismatch_flag,
       CASE WHEN pos_order_timestamp IS NOT NULL
                 AND SUBSTR(pos_order_timestamp, 12, 5) >= '23:30' THEN 1 ELSE 0 END AS midnight_window_flag,
       -- refund asymmetry: platform refunded (partial) but POS holds a different refund
       CASE WHEN missing_pos_flag = 0 AND platform_status = 'COMPLETED' AND platform_refund_gbp > 0
                 AND ABS(platform_refund_gbp / (1 + contract_markup_rate) - COALESCE(pos_refund_gbp, 0)) > 0.05
            THEN 1 ELSE 0 END                                                       AS refund_asymmetry_flag,
       -- commission overcharge: billed above the contracted tier (beyond rounding)
       CASE WHEN platform_status = 'COMPLETED'
                 AND billed_commission_gbp - commission_at_contract_rate_gbp > 0.02
            THEN 1 ELSE 0 END                                                       AS commission_overcharge_flag,
       CASE WHEN platform_status = 'COMPLETED'
                 AND commission_at_contract_rate_gbp - billed_commission_gbp > 0.02
            THEN 1 ELSE 0 END                                                       AS commission_undercharge_flag,
       -- price basis drift: platform item value differs from POS base x (1 + markup)
       CASE WHEN expected_item_gross_gbp IS NOT NULL
                 AND ABS(platform_item_gross_gbp - expected_item_gross_gbp) > 0.05
            THEN 1 ELSE 0 END                                                       AS price_drift_flag,
       ROUND(billed_commission_gbp - commission_at_contract_rate_gbp, 2)            AS commission_variance_gbp
FROM recon_order_base b;

DROP TABLE IF EXISTS recon_order_level;
CREATE TABLE recon_order_level AS
SELECT c.*,
       CASE WHEN expected_net_payout_gbp IS NULL THEN NULL
            ELSE ROUND(expected_net_payout_gbp - platform_net_payout_gbp, 2) END AS payout_variance_gbp,
       CASE
           WHEN missing_pos_flag = 1 THEN 'NOT_COMPARABLE'
           WHEN ABS(expected_net_payout_gbp - platform_net_payout_gbp) <= 0.05 THEN 'WITHIN_TOLERANCE'
           WHEN ABS(expected_net_payout_gbp - platform_net_payout_gbp) <= 0.50 THEN 'MINOR_VARIANCE'
           ELSE 'MATERIAL_VARIANCE'
       END AS tolerance_band,
       CASE
           WHEN missing_pos_flag = 1                                   THEN 'MISSING_POS_SYNC'
           WHEN duplicate_pos_flag = 1                                 THEN 'DUPLICATE_POS_ENTRY'
           WHEN refund_asymmetry_flag = 1                              THEN 'REFUND_ASYMMETRY'
           WHEN commission_overcharge_flag = 1                         THEN 'COMMISSION_OVERCHARGE'
           WHEN price_drift_flag = 1                                   THEN 'PRICE_MARKUP_DRIFT'
           WHEN commission_undercharge_flag = 1                        THEN 'VAT_BASE_DRIFT'
           WHEN timing_mismatch_flag = 1                               THEN 'TIMING_MIDNIGHT_CUTOFF'
           WHEN expected_net_payout_gbp IS NOT NULL
                AND ABS(expected_net_payout_gbp - platform_net_payout_gbp) > 0.05 THEN 'UNEXPLAINED_VARIANCE'
           ELSE 'MATCHED'
       END AS primary_exception
FROM recon_order_calc c;

-- POS delivery records with no platform statement line (orphans on the POS side)
DROP TABLE IF EXISTS recon_pos_orphans;
CREATE TABLE recon_pos_orphans AS
SELECT p.*
FROM pos_delivery_consolidated p
LEFT JOIN stg_platform l ON l.platform = p.platform AND l.external_order_id = p.external_order_id
WHERE l.external_order_id IS NULL;

-- -----------------------------------------------------------------------------
-- 3. Payout-batch platform <-> bank match
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS recon_bank_batch;
CREATE TABLE recon_bank_batch AS
WITH platform_batch AS (
    SELECT payout_batch_id,
           platform,
           store_id,
           MIN(platform_business_date) AS first_business_date,
           MAX(platform_business_date) AS last_business_date,
           COUNT(*)                    AS platform_orders,
           ROUND(SUM(net_payout_gbp), 2) AS platform_net_payout_gbp
    FROM stg_platform
    GROUP BY payout_batch_id, platform, store_id
),
bank_batch AS (
    SELECT payout_batch_id,
           COUNT(*)                  AS bank_credit_count,
           MIN(deposit_date)         AS first_deposit_date,
           MAX(deposit_date)         AS last_deposit_date,
           ROUND(SUM(amount_gbp), 2) AS bank_received_gbp
    FROM stg_bank
    GROUP BY payout_batch_id
),
sched AS (
    SELECT pb.*,
           -- week ending Sunday of the batch (batch id ends with week start yyyymmdd)
           DATE(SUBSTR(pb.payout_batch_id, -8, 4) || '-' || SUBSTR(pb.payout_batch_id, -4, 2) || '-'
                || SUBSTR(pb.payout_batch_id, -2, 2), '+6 days') AS payout_week_end
    FROM platform_batch pb
)
SELECT s.payout_batch_id,
       s.platform,
       s.store_id,
       st.store_name,
       s.payout_week_end,
       STRFTIME('%Y-%m', s.payout_week_end)                        AS payout_month,
       DATE(s.payout_week_end, '+' || rc.payout_lag_days || ' days') AS expected_deposit_date,
       s.platform_orders,
       s.platform_net_payout_gbp,
       COALESCE(b.bank_credit_count, 0)                           AS bank_credit_count,
       b.first_deposit_date,
       b.last_deposit_date,
       COALESCE(b.bank_received_gbp, 0)                           AS bank_received_gbp,
       ROUND(s.platform_net_payout_gbp - COALESCE(b.bank_received_gbp, 0), 2) AS bank_variance_gbp,
       CASE WHEN b.first_deposit_date IS NULL THEN NULL
            ELSE CAST(JULIANDAY(b.first_deposit_date)
                      - JULIANDAY(DATE(s.payout_week_end, '+' || rc.payout_lag_days || ' days')) AS INTEGER)
       END                                                         AS deposit_delay_days,
       CASE
           WHEN b.payout_batch_id IS NULL THEN 'MISSING_DEPOSIT'
           WHEN s.platform_net_payout_gbp - b.bank_received_gbp > 0.05 THEN 'BANK_SHORT_PAY'
           WHEN b.bank_received_gbp - s.platform_net_payout_gbp > 0.05 THEN 'BANK_OVER_PAY'
           WHEN JULIANDAY(b.first_deposit_date)
                - JULIANDAY(DATE(s.payout_week_end, '+' || rc.payout_lag_days || ' days')) > 1 THEN 'SETTLEMENT_LAG'
           WHEN b.bank_credit_count > 1 THEN 'MATCHED_SPLIT_DEPOSIT'
           ELSE 'MATCHED'
       END                                                         AS batch_status
FROM sched s
LEFT JOIN bank_batch b ON b.payout_batch_id = s.payout_batch_id
LEFT JOIN stg_store st ON st.store_id = s.store_id
LEFT JOIN (SELECT platform, MAX(payout_lag_days) AS payout_lag_days FROM stg_rate_card GROUP BY platform) rc
       ON rc.platform = s.platform;

-- -----------------------------------------------------------------------------
-- 4. Summaries
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS recon_exception_summary;
CREATE TABLE recon_exception_summary AS
SELECT primary_exception,
       COUNT(*)                                                   AS orders,
       ROUND(100.0 * COUNT(*) / (SELECT COUNT(*) FROM recon_order_level), 2) AS pct_of_platform_orders,
       ROUND(SUM(COALESCE(platform_net_payout_gbp, 0)), 2)         AS platform_net_payout_gbp,
       ROUND(SUM(COALESCE(payout_variance_gbp, 0)), 2)             AS payout_variance_gbp,
       SUM(CASE WHEN tolerance_band = 'WITHIN_TOLERANCE' THEN 1 ELSE 0 END) AS within_tolerance_orders,
       SUM(CASE WHEN tolerance_band = 'MATERIAL_VARIANCE' THEN 1 ELSE 0 END) AS material_variance_orders
FROM recon_order_level
GROUP BY primary_exception
ORDER BY orders DESC;

DROP TABLE IF EXISTS recon_tolerance_summary;
CREATE TABLE recon_tolerance_summary AS
SELECT tolerance_band,
       COUNT(*) AS orders,
       ROUND(100.0 * COUNT(*) / (SELECT COUNT(*) FROM recon_order_level), 2) AS pct_of_platform_orders,
       ROUND(SUM(COALESCE(payout_variance_gbp, 0)), 2) AS payout_variance_gbp
FROM recon_order_level
GROUP BY tolerance_band;

DROP TABLE IF EXISTS recon_bank_summary;
CREATE TABLE recon_bank_summary AS
SELECT batch_status,
       COUNT(*)                                   AS payout_batches,
       ROUND(SUM(platform_net_payout_gbp), 2)     AS platform_net_payout_gbp,
       ROUND(SUM(bank_received_gbp), 2)           AS bank_received_gbp,
       ROUND(SUM(bank_variance_gbp), 2)           AS bank_variance_gbp
FROM recon_bank_batch
GROUP BY batch_status
ORDER BY payout_batches DESC;

-- Three-way control totals: POS-derived expectation -> platform statement -> bank
DROP TABLE IF EXISTS recon_three_way_summary;
CREATE TABLE recon_three_way_summary AS
SELECT (SELECT COUNT(*) FROM recon_order_level)                                   AS platform_orders,
       (SELECT COUNT(*) FROM recon_order_level WHERE missing_pos_flag = 0)        AS orders_matched_to_pos,
       (SELECT COUNT(*) FROM recon_order_level WHERE missing_pos_flag = 1)        AS orders_missing_in_pos,
       (SELECT COUNT(*) FROM recon_pos_orphans)                                   AS pos_orders_missing_on_platform,
       (SELECT ROUND(SUM(expected_net_payout_gbp), 2) FROM recon_order_level)     AS expected_net_payout_gbp,
       (SELECT ROUND(SUM(platform_net_payout_gbp), 2) FROM recon_order_level)     AS platform_net_payout_gbp,
       (SELECT ROUND(SUM(bank_received_gbp), 2) FROM recon_bank_batch)            AS bank_received_gbp,
       (SELECT ROUND(SUM(platform_net_payout_gbp) - SUM(bank_received_gbp), 2) FROM recon_bank_batch)
                                                                                  AS platform_to_bank_gap_gbp,
       (SELECT COUNT(*) FROM recon_bank_batch)                                    AS payout_batches;
