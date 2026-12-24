-- =============================================================================
-- 04_sla_and_recovery_kpis.sql
-- Multi-Channel POS, Deliveroo & Uber Eats Reconciliation (SYNTHETIC DATA)
--
-- Purpose : Reconciliation performance KPIs, recoverable dispute value, monthly
--           variance and recovery trend, store-level data-quality scorecard, and
--           the expected -> platform -> bank waterfall bridge.
-- Depends on: 03_leakage_and_root_cause.sql
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Executive KPI summary (metric, value, unit)
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS kpi_executive_summary;
CREATE TABLE kpi_executive_summary AS
WITH o AS (SELECT * FROM recon_order_level),
eff AS (SELECT * FROM leakage_order_effects)
SELECT 1 AS kpi_order, 'POS transactions loaded' AS kpi,
       (SELECT COUNT(*) FROM stg_pos_all) AS value, 'transactions' AS unit
UNION ALL SELECT 2, 'Underlying orders simulated',
       (SELECT COUNT(*) FROM stg_pos_all) - (SELECT COUNT(*) FROM pos_delivery_consolidated WHERE duplicate_pos_flag = 1)
         + (SELECT COUNT(*) FROM o WHERE missing_pos_flag = 1), 'orders'
UNION ALL SELECT 3, 'Platform orders (Deliveroo + Uber Eats)', (SELECT COUNT(*) FROM o), 'orders'
UNION ALL SELECT 4, 'Auto-matched orders (primary status MATCHED)',
       (SELECT COUNT(*) FROM o WHERE primary_exception = 'MATCHED'), 'orders'
UNION ALL SELECT 5, 'Auto-match rate',
       (SELECT ROUND(100.0 * SUM(CASE WHEN primary_exception = 'MATCHED' THEN 1 ELSE 0 END) / COUNT(*), 2) FROM o), 'percent'
UNION ALL SELECT 6, 'Clean-value match rate (within GBP 0.05 and no exception flag)',
       (SELECT ROUND(100.0 * SUM(CASE WHEN primary_exception IN ('MATCHED', 'TIMING_MIDNIGHT_CUTOFF') THEN 1 ELSE 0 END) / COUNT(*), 2) FROM o), 'percent'
UNION ALL SELECT 7, 'Orders with any exception (incl. timing)',
       (SELECT COUNT(*) FROM o WHERE primary_exception <> 'MATCHED'), 'orders'
UNION ALL SELECT 8, 'Exception rate (incl. timing)',
       (SELECT ROUND(100.0 * SUM(CASE WHEN primary_exception <> 'MATCHED' THEN 1 ELSE 0 END) / COUNT(*), 2) FROM o), 'percent'
UNION ALL SELECT 9, 'Orders with value-affecting or control exceptions (excl. timing)',
       (SELECT COUNT(*) FROM o WHERE primary_exception NOT IN ('MATCHED', 'TIMING_MIDNIGHT_CUTOFF')), 'orders'
UNION ALL SELECT 10, 'Platform net payout', (SELECT ROUND(SUM(platform_net_payout_gbp), 2) FROM o), 'GBP'
UNION ALL SELECT 11, 'Bank credits received', (SELECT ROUND(SUM(bank_received_gbp), 2) FROM recon_bank_batch), 'GBP'
UNION ALL SELECT 12, 'Commission overcharge',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_type = 'COMMISSION_OVERCHARGE'), 'GBP'
UNION ALL SELECT 13, 'Price / markup drift',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_type = 'PRICE_MARKUP_DRIFT'), 'GBP'
UNION ALL SELECT 14, 'Bank short-pay',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_type = 'BANK_SHORT_PAY'), 'GBP'
UNION ALL SELECT 15, 'Recoverable dispute value',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_class = 'Recoverable leakage'), 'GBP'
UNION ALL SELECT 16, 'Recoverable dispute value as % of platform net payout',
       (SELECT ROUND(100.0 * (SELECT SUM(value_gbp) FROM eff WHERE effect_class = 'Recoverable leakage')
                     / SUM(platform_net_payout_gbp), 3) FROM o), 'percent'
UNION ALL SELECT 17, 'Refund asymmetry POS overstatement',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_type = 'REFUND_ASYMMETRY'), 'GBP'
UNION ALL SELECT 18, 'Duplicate POS entry overstatement',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_type = 'DUPLICATE_POS_ENTRY'), 'GBP'
UNION ALL SELECT 19, 'Missing POS sync unrecorded net payout',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_type = 'MISSING_POS_SYNC'), 'GBP'
UNION ALL SELECT 20, 'VAT base drift (favourable undercharge)',
       (SELECT ROUND(SUM(value_gbp), 2) FROM eff WHERE effect_type = 'VAT_BASE_DRIFT'), 'GBP'
UNION ALL SELECT 21, 'Payout batches', (SELECT COUNT(*) FROM recon_bank_batch), 'batches'
UNION ALL SELECT 22, 'Payout batches settled on time and in full',
       (SELECT COUNT(*) FROM recon_bank_batch WHERE batch_status IN ('MATCHED', 'MATCHED_SPLIT_DEPOSIT')), 'batches'
UNION ALL SELECT 23, 'Bank settlement timeliness',
       (SELECT ROUND(100.0 * SUM(CASE WHEN COALESCE(deposit_delay_days, 99) <= 1 THEN 1 ELSE 0 END) / COUNT(*), 2)
        FROM recon_bank_batch), 'percent';

-- -----------------------------------------------------------------------------
-- 2. Store data-quality scorecard
--    Component scores are the percentage of platform orders at the store that are
--    free of the relevant defect. Overall score = weighted average:
--    completeness 25%, uniqueness 15%, accuracy 30%, refund integrity 15%,
--    timeliness 15%.
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS store_dq_scorecard;
CREATE TABLE store_dq_scorecard AS
WITH o AS (
    SELECT store_id, store_name,
           COUNT(*) AS platform_orders,
           SUM(missing_pos_flag) AS missing_pos_orders,
           SUM(duplicate_pos_flag) AS duplicate_pos_orders,
           SUM(commission_overcharge_flag) AS commission_overcharge_orders,
           SUM(price_drift_flag) AS price_drift_orders,
           SUM(commission_undercharge_flag) AS vat_drift_orders,
           SUM(refund_asymmetry_flag) AS refund_asymmetry_orders,
           SUM(timing_mismatch_flag) AS timing_mismatch_orders,
           SUM(CASE WHEN primary_exception <> 'MATCHED' THEN 1 ELSE 0 END) AS exception_orders,
           ROUND(SUM(platform_net_payout_gbp), 2) AS platform_net_payout_gbp
    FROM recon_order_level
    GROUP BY store_id, store_name
),
posdq AS (
    SELECT store_id, COUNT(*) AS pos_dq_defects
    FROM stg_pos_all
    WHERE gross_amount_gbp IS NULL OR timestamp_repaired_flag = 1
       OR channel_raw NOT IN ('IN_STORE', 'DELIVEROO', 'UBER_EATS')
    GROUP BY store_id
),
bank AS (
    SELECT store_id,
           COUNT(*) AS payout_batches,
           SUM(CASE WHEN batch_status = 'BANK_SHORT_PAY' THEN 1 ELSE 0 END) AS short_paid_batches,
           SUM(CASE WHEN COALESCE(deposit_delay_days, 99) > 1 THEN 1 ELSE 0 END) AS late_batches
    FROM recon_bank_batch GROUP BY store_id
),
lk AS (
    SELECT store_id, recoverable_leakage_gbp, books_discrepancy_gbp FROM leakage_by_store
),
scored AS (
    SELECT o.*,
           COALESCE(p.pos_dq_defects, 0) AS pos_dq_defects,
           b.payout_batches, b.short_paid_batches, b.late_batches,
           lk.recoverable_leakage_gbp, lk.books_discrepancy_gbp,
           ROUND(100.0 * (o.platform_orders - o.missing_pos_orders) / o.platform_orders, 2) AS completeness_score,
           ROUND(100.0 * (o.platform_orders - o.duplicate_pos_orders) / o.platform_orders, 2) AS uniqueness_score,
           ROUND(100.0 * (o.platform_orders - o.commission_overcharge_orders - o.price_drift_orders
                          - o.vat_drift_orders) / o.platform_orders, 2) AS accuracy_score,
           ROUND(100.0 * (o.platform_orders - o.refund_asymmetry_orders) / o.platform_orders, 2) AS refund_integrity_score,
           ROUND(100.0 * (o.platform_orders - o.timing_mismatch_orders) / o.platform_orders, 2) AS timeliness_score
    FROM o
    LEFT JOIN posdq p ON p.store_id = o.store_id
    LEFT JOIN bank b ON b.store_id = o.store_id
    LEFT JOIN lk ON lk.store_id = o.store_id
)
SELECT store_id, store_name, platform_orders, platform_net_payout_gbp,
       missing_pos_orders, duplicate_pos_orders, commission_overcharge_orders, price_drift_orders,
       vat_drift_orders, refund_asymmetry_orders, timing_mismatch_orders, exception_orders,
       ROUND(100.0 * exception_orders / platform_orders, 2) AS exception_rate_pct,
       pos_dq_defects, payout_batches, short_paid_batches, late_batches,
       completeness_score, uniqueness_score, accuracy_score, refund_integrity_score, timeliness_score,
       ROUND(0.25 * completeness_score + 0.15 * uniqueness_score + 0.30 * accuracy_score
             + 0.15 * refund_integrity_score + 0.15 * timeliness_score, 2) AS overall_dq_score,
       recoverable_leakage_gbp, books_discrepancy_gbp
FROM scored
ORDER BY store_id;

-- -----------------------------------------------------------------------------
-- 3. Monthly variance and recovery trend
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS monthly_variance_trend;
CREATE TABLE monthly_variance_trend AS
WITH o AS (
    SELECT order_month,
           COUNT(*) AS platform_orders,
           ROUND(100.0 * SUM(CASE WHEN primary_exception = 'MATCHED' THEN 1 ELSE 0 END) / COUNT(*), 2) AS auto_match_rate_pct,
           ROUND(100.0 * SUM(CASE WHEN primary_exception <> 'MATCHED' THEN 1 ELSE 0 END) / COUNT(*), 2) AS exception_rate_pct,
           ROUND(SUM(platform_net_payout_gbp), 2) AS platform_net_payout_gbp,
           ROUND(SUM(COALESCE(payout_variance_gbp, 0)), 2) AS order_payout_variance_gbp
    FROM recon_order_level GROUP BY order_month
),
b AS (
    SELECT payout_month AS order_month,
           ROUND(SUM(bank_variance_gbp), 2) AS bank_short_pay_gbp,
           SUM(CASE WHEN batch_status = 'SETTLEMENT_LAG' THEN 1 ELSE 0 END) AS late_batches
    FROM recon_bank_batch GROUP BY payout_month
)
SELECT o.order_month,
       o.platform_orders,
       o.auto_match_rate_pct,
       o.exception_rate_pct,
       o.platform_net_payout_gbp,
       o.order_payout_variance_gbp,
       COALESCE(l.commission_overcharge_gbp, 0) AS commission_overcharge_gbp,
       COALESCE(l.price_markup_drift_gbp, 0) AS price_markup_drift_gbp,
       COALESCE(b.bank_short_pay_gbp, 0) AS bank_short_pay_gbp,
       COALESCE(l.recoverable_leakage_gbp, 0) AS recoverable_leakage_gbp,
       COALESCE(l.refund_asymmetry_pos_overstatement_gbp, 0) AS refund_asymmetry_pos_overstatement_gbp,
       COALESCE(b.late_batches, 0) AS late_batches
FROM o
LEFT JOIN leakage_by_month l ON l.order_month = o.order_month
LEFT JOIN b ON b.order_month = o.order_month
ORDER BY o.order_month;

-- -----------------------------------------------------------------------------
-- 4. Waterfall bridge: expected net payout -> platform statement -> bank
--    Positive steps increase cash, negative steps reduce it.
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS reconciliation_waterfall;
CREATE TABLE reconciliation_waterfall AS
WITH m AS (SELECT * FROM recon_order_level WHERE missing_pos_flag = 0),
comp AS (
    SELECT
      (SELECT ROUND(SUM(expected_net_payout_gbp), 2) FROM m) AS expected_net,
      (SELECT ROUND(SUM(value_gbp), 2) FROM leakage_order_effects WHERE effect_type = 'COMMISSION_OVERCHARGE') AS overcharge,
      (SELECT ROUND(SUM(value_gbp), 2) FROM leakage_order_effects WHERE effect_type = 'PRICE_MARKUP_DRIFT') AS drift,
      (SELECT ROUND(SUM(value_gbp), 2) FROM leakage_order_effects WHERE effect_type = 'VAT_BASE_DRIFT') AS vat,
      (SELECT ROUND(SUM(platform_net_payout_gbp), 2) FROM m) AS matched_platform_net,
      (SELECT ROUND(SUM(platform_net_payout_gbp), 2) FROM recon_order_level WHERE missing_pos_flag = 1) AS missing_net,
      (SELECT ROUND(SUM(platform_net_payout_gbp), 2) FROM recon_order_level) AS platform_net,
      (SELECT ROUND(SUM(bank_variance_gbp), 2) FROM recon_bank_batch) AS short_pay,
      (SELECT ROUND(SUM(bank_received_gbp), 2) FROM recon_bank_batch) AS bank
)
SELECT 1 AS step_order, 'Expected net payout (POS x contract)' AS step, 'total' AS step_type, expected_net AS amount_gbp FROM comp
UNION ALL SELECT 2, 'Commission overcharge', 'decrease', -overcharge FROM comp
UNION ALL SELECT 3, 'Price / markup drift', 'decrease', -drift FROM comp
UNION ALL SELECT 4, 'VAT base drift (favourable)', 'increase', vat FROM comp
UNION ALL SELECT 5, 'Rounding residual', 'residual',
       ROUND(matched_platform_net - (expected_net - overcharge - drift + vat), 2) FROM comp
UNION ALL SELECT 6, 'Platform net payout (POS-matched orders)', 'subtotal', matched_platform_net FROM comp
UNION ALL SELECT 7, 'Orders missing from POS', 'increase', missing_net FROM comp
UNION ALL SELECT 8, 'Platform statement net payout', 'subtotal', platform_net FROM comp
UNION ALL SELECT 9, 'Bank short-pay', 'decrease', -short_pay FROM comp
UNION ALL SELECT 10, 'Bank credits received', 'total', bank FROM comp;

-- -----------------------------------------------------------------------------
-- 5. Exception register (order level) for downstream dispute workflow
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS exception_register;
CREATE TABLE exception_register AS
SELECT platform, external_order_id, store_id, store_name, order_placed_at, order_type,
       platform_status, primary_exception, tolerance_band,
       pos_gross_gbp, expected_net_payout_gbp, platform_net_payout_gbp, payout_variance_gbp,
       contract_commission_rate, commission_rate_billed, commission_variance_gbp,
       CASE WHEN primary_exception IN ('COMMISSION_OVERCHARGE', 'PRICE_MARKUP_DRIFT') THEN 'Dispute with platform'
            WHEN primary_exception IN ('REFUND_ASYMMETRY', 'DUPLICATE_POS_ENTRY') THEN 'POS correction'
            WHEN primary_exception = 'MISSING_POS_SYNC' THEN 'POS back-posting'
            WHEN primary_exception = 'TIMING_MIDNIGHT_CUTOFF' THEN 'Auto-clear (timing)'
            WHEN primary_exception = 'VAT_BASE_DRIFT' THEN 'Monitor (favourable)'
            ELSE 'No action' END AS routing_action
FROM recon_order_level
WHERE primary_exception <> 'MATCHED'
ORDER BY platform, order_placed_at;
