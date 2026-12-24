-- =============================================================================
-- 03_leakage_and_root_cause.sql
-- Multi-Channel POS, Deliveroo & Uber Eats Reconciliation (SYNTHETIC DATA)
--
-- Purpose : Quantify the financial effect of every exception, independently of the
--           priority-based primary classification, and attribute it by channel,
--           store and month. Audit billed commission against the contract rate card.
--
-- Financial effect categories (value_gbp > 0 means money lost / at risk):
--   COMMISSION_OVERCHARGE  billed commission - commission at contracted tier (> 0)
--   PRICE_MARKUP_DRIFT     payout lost because platform item value < POS base x (1+markup)
--   BANK_SHORT_PAY         platform batch payout - bank credits received (> 0)
--   REFUND_ASYMMETRY       platform refund (converted to POS base price) not booked in POS
--                          -> POS revenue overstatement; cash already correctly reduced
--   DUPLICATE_POS_ENTRY    POS net sales recorded twice for one platform order
--   MISSING_POS_SYNC       platform net payout of orders absent from the POS (unrecorded sales)
-- Favourable / timing items (reported separately, never netted into leakage):
--   VAT_BASE_DRIFT         commission billed on a VAT-exclusive base (undercharge)
--   TIMING_MIDNIGHT_CUTOFF date shift only, no value difference
--   SETTLEMENT_LAG         deposit later than contracted lag, amount correct
--
-- Recoverable dispute value = COMMISSION_OVERCHARGE + PRICE_MARKUP_DRIFT + BANK_SHORT_PAY
-- Depends on: 02_three_way_reconciliation.sql
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Order-level financial effects (one row per order per applicable effect)
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS leakage_order_effects;
CREATE TABLE leakage_order_effects AS
-- Commission overcharge
SELECT platform, store_id, store_name, order_month, external_order_id,
       'COMMISSION_OVERCHARGE' AS effect_type, 'Recoverable leakage' AS effect_class,
       ROUND(billed_commission_gbp - commission_at_contract_rate_gbp, 2) AS value_gbp
FROM recon_order_level
WHERE commission_overcharge_flag = 1
UNION ALL
-- Markup / price drift: lost item value net of the commission that would have applied
SELECT platform, store_id, store_name, order_month, external_order_id,
       'PRICE_MARKUP_DRIFT', 'Recoverable leakage',
       ROUND((expected_item_gross_gbp - platform_item_gross_gbp)
             - (ROUND(expected_item_gross_gbp * contract_commission_rate, 2)
                - ROUND(platform_item_gross_gbp * contract_commission_rate, 2)), 2)
FROM recon_order_level
WHERE price_drift_flag = 1 AND platform_status = 'COMPLETED'
UNION ALL
-- VAT base drift (favourable undercharge)
SELECT platform, store_id, store_name, order_month, external_order_id,
       'VAT_BASE_DRIFT', 'Favourable variance',
       ROUND(commission_at_contract_rate_gbp - billed_commission_gbp, 2)
FROM recon_order_level
WHERE commission_undercharge_flag = 1
UNION ALL
-- Refund asymmetry: POS overstatement at POS base price
SELECT platform, store_id, store_name, order_month, external_order_id,
       'REFUND_ASYMMETRY', 'Books discrepancy',
       ROUND(platform_refund_gbp / (1 + contract_markup_rate) - COALESCE(pos_refund_gbp, 0), 2)
FROM recon_order_level
WHERE refund_asymmetry_flag = 1
UNION ALL
-- Duplicate POS entries: overstatement = all POS rows - canonical row
SELECT p.platform, p.store_id, s.store_name, SUBSTR(p.pos_business_date, 1, 7), p.external_order_id,
       'DUPLICATE_POS_ENTRY', 'Books discrepancy',
       ROUND(p.pos_net_sales_all_rows - p.pos_net_sales_gbp, 2)
FROM pos_delivery_consolidated p
LEFT JOIN stg_store s ON s.store_id = p.store_id
WHERE p.duplicate_pos_flag = 1
UNION ALL
-- Missing POS sync: sales recorded by the platform but absent from the POS
SELECT platform, store_id, store_name, order_month, external_order_id,
       'MISSING_POS_SYNC', 'Unrecorded sales',
       ROUND(platform_net_payout_gbp, 2)
FROM recon_order_level
WHERE missing_pos_flag = 1 AND platform_status = 'COMPLETED'
UNION ALL
-- Bank short payments (batch level; month = payout week-ending month)
SELECT b.platform, b.store_id, b.store_name, b.payout_month, b.payout_batch_id,
       'BANK_SHORT_PAY', 'Recoverable leakage',
       b.bank_variance_gbp
FROM recon_bank_batch b
WHERE b.batch_status = 'BANK_SHORT_PAY';

-- -----------------------------------------------------------------------------
-- 2. Leakage by exception type
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS leakage_by_exception_type;
CREATE TABLE leakage_by_exception_type AS
SELECT effect_type,
       effect_class,
       COUNT(*)                       AS affected_records,
       ROUND(SUM(value_gbp), 2)       AS value_gbp,
       ROUND(AVG(value_gbp), 2)       AS avg_value_gbp
FROM leakage_order_effects
GROUP BY effect_type, effect_class
ORDER BY CASE effect_class WHEN 'Recoverable leakage' THEN 1 WHEN 'Books discrepancy' THEN 2
                           WHEN 'Unrecorded sales' THEN 3 ELSE 4 END,
         value_gbp DESC;

-- -----------------------------------------------------------------------------
-- 3. Leakage by channel, store and month (recoverable vs other effects)
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS leakage_by_channel;
CREATE TABLE leakage_by_channel AS
SELECT platform,
       effect_type,
       effect_class,
       COUNT(*)                 AS affected_records,
       ROUND(SUM(value_gbp), 2) AS value_gbp
FROM leakage_order_effects
GROUP BY platform, effect_type, effect_class
ORDER BY platform, effect_class, value_gbp DESC;

DROP TABLE IF EXISTS leakage_channel_summary;
CREATE TABLE leakage_channel_summary AS
SELECT e.platform,
       (SELECT COUNT(*) FROM recon_order_level o WHERE o.platform = e.platform) AS platform_orders,
       ROUND(SUM(CASE WHEN effect_type = 'COMMISSION_OVERCHARGE' THEN value_gbp ELSE 0 END), 2) AS commission_overcharge_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'PRICE_MARKUP_DRIFT' THEN value_gbp ELSE 0 END), 2)    AS price_markup_drift_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'BANK_SHORT_PAY' THEN value_gbp ELSE 0 END), 2)        AS bank_short_pay_gbp,
       ROUND(SUM(CASE WHEN effect_class = 'Recoverable leakage' THEN value_gbp ELSE 0 END), 2)  AS recoverable_leakage_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'REFUND_ASYMMETRY' THEN value_gbp ELSE 0 END), 2)      AS refund_asymmetry_pos_overstatement_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'DUPLICATE_POS_ENTRY' THEN value_gbp ELSE 0 END), 2)   AS duplicate_pos_overstatement_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'MISSING_POS_SYNC' THEN value_gbp ELSE 0 END), 2)      AS missing_pos_unrecorded_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'VAT_BASE_DRIFT' THEN value_gbp ELSE 0 END), 2)        AS vat_base_undercharge_gbp
FROM leakage_order_effects e
GROUP BY e.platform
ORDER BY e.platform;

DROP TABLE IF EXISTS leakage_by_store;
CREATE TABLE leakage_by_store AS
SELECT e.store_id,
       e.store_name,
       ROUND(SUM(CASE WHEN effect_type = 'COMMISSION_OVERCHARGE' THEN value_gbp ELSE 0 END), 2) AS commission_overcharge_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'PRICE_MARKUP_DRIFT' THEN value_gbp ELSE 0 END), 2)    AS price_markup_drift_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'BANK_SHORT_PAY' THEN value_gbp ELSE 0 END), 2)        AS bank_short_pay_gbp,
       ROUND(SUM(CASE WHEN effect_class = 'Recoverable leakage' THEN value_gbp ELSE 0 END), 2)  AS recoverable_leakage_gbp,
       ROUND(SUM(CASE WHEN effect_class IN ('Books discrepancy', 'Unrecorded sales') THEN value_gbp ELSE 0 END), 2)
                                                                                              AS books_discrepancy_gbp
FROM leakage_order_effects e
GROUP BY e.store_id, e.store_name
ORDER BY e.store_id;

DROP TABLE IF EXISTS leakage_by_month;
CREATE TABLE leakage_by_month AS
SELECT order_month,
       ROUND(SUM(CASE WHEN effect_type = 'COMMISSION_OVERCHARGE' THEN value_gbp ELSE 0 END), 2) AS commission_overcharge_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'PRICE_MARKUP_DRIFT' THEN value_gbp ELSE 0 END), 2)    AS price_markup_drift_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'BANK_SHORT_PAY' THEN value_gbp ELSE 0 END), 2)        AS bank_short_pay_gbp,
       ROUND(SUM(CASE WHEN effect_class = 'Recoverable leakage' THEN value_gbp ELSE 0 END), 2)  AS recoverable_leakage_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'REFUND_ASYMMETRY' THEN value_gbp ELSE 0 END), 2)      AS refund_asymmetry_pos_overstatement_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'VAT_BASE_DRIFT' THEN value_gbp ELSE 0 END), 2)        AS vat_base_undercharge_gbp
FROM leakage_order_effects
GROUP BY order_month
ORDER BY order_month;

-- Channel x exception matrix of recoverable leakage (feeds the stacked bar chart)
DROP TABLE IF EXISTS leakage_channel_exception_matrix;
CREATE TABLE leakage_channel_exception_matrix AS
SELECT platform,
       ROUND(SUM(CASE WHEN effect_type = 'COMMISSION_OVERCHARGE' THEN value_gbp ELSE 0 END), 2) AS commission_overcharge_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'PRICE_MARKUP_DRIFT' THEN value_gbp ELSE 0 END), 2)    AS price_markup_drift_gbp,
       ROUND(SUM(CASE WHEN effect_type = 'BANK_SHORT_PAY' THEN value_gbp ELSE 0 END), 2)        AS bank_short_pay_gbp,
       ROUND(SUM(CASE WHEN effect_class = 'Recoverable leakage' THEN value_gbp ELSE 0 END), 2)  AS recoverable_leakage_gbp
FROM leakage_order_effects
GROUP BY platform
ORDER BY platform;

-- -----------------------------------------------------------------------------
-- 4. Contract vs billed commission audit (by platform and order type / tier)
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS commission_contract_audit;
CREATE TABLE commission_contract_audit AS
SELECT o.platform,
       o.order_type,
       o.contract_tier,
       o.contract_commission_rate,
       COUNT(*)                                                     AS completed_orders,
       ROUND(SUM(o.platform_item_gross_gbp), 2)                      AS platform_item_gross_gbp,
       ROUND(SUM(o.commission_at_contract_rate_gbp), 2)              AS contract_commission_gbp,
       ROUND(SUM(o.billed_commission_gbp), 2)                        AS billed_commission_gbp,
       ROUND(SUM(o.billed_commission_gbp - o.commission_at_contract_rate_gbp), 2) AS commission_variance_gbp,
       SUM(o.commission_overcharge_flag)                             AS overcharged_orders,
       ROUND(SUM(CASE WHEN o.commission_overcharge_flag = 1
                      THEN o.billed_commission_gbp - o.commission_at_contract_rate_gbp ELSE 0 END), 2)
                                                                     AS overcharge_gbp,
       ROUND(100.0 * SUM(CASE WHEN o.billed_commission_gbp - o.commission_at_contract_rate_gbp > 0.02 THEN 1 ELSE 0 END)
             / COUNT(*), 2)                                          AS overcharge_incidence_pct,
       ROUND(AVG(o.commission_rate_billed), 4)                       AS avg_billed_rate
FROM recon_order_level o
WHERE o.platform_status = 'COMPLETED'
GROUP BY o.platform, o.order_type, o.contract_tier, o.contract_commission_rate
ORDER BY o.platform, o.order_type;

-- Billed-rate distribution vs contract for promo / bundle orders (root cause evidence)
DROP TABLE IF EXISTS commission_rate_mismatch_detail;
CREATE TABLE commission_rate_mismatch_detail AS
SELECT platform,
       order_type,
       contract_commission_rate,
       commission_rate_billed,
       CASE WHEN ABS(commission_rate_billed - standard_tier_rate) < 0.0001
                 AND order_type <> 'STANDARD' THEN 'Billed at STANDARD tier'
            WHEN ABS(commission_rate_billed - contract_commission_rate) < 0.0001 THEN 'Billed at contracted tier'
            ELSE 'Other rate' END AS billed_tier_assessment,
       COUNT(*) AS orders,
       ROUND(SUM(billed_commission_gbp - commission_at_contract_rate_gbp), 2) AS commission_variance_gbp
FROM recon_order_level
WHERE platform_status = 'COMPLETED'
GROUP BY platform, order_type, contract_commission_rate, commission_rate_billed, billed_tier_assessment
ORDER BY platform, order_type, commission_rate_billed;

-- -----------------------------------------------------------------------------
-- 5. Root-cause summary: exception -> process root cause -> owner -> control
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS root_cause_summary;
CREATE TABLE root_cause_summary AS
WITH counts AS (
    SELECT effect_type, COUNT(*) AS records, ROUND(SUM(value_gbp), 2) AS value_gbp
    FROM leakage_order_effects GROUP BY effect_type
    UNION ALL
    SELECT 'TIMING_MIDNIGHT_CUTOFF', COUNT(*), 0.0 FROM recon_order_level WHERE timing_mismatch_flag = 1
    UNION ALL
    SELECT 'SETTLEMENT_LAG', COUNT(*), 0.0 FROM recon_bank_batch WHERE batch_status = 'SETTLEMENT_LAG'
    UNION ALL
    SELECT 'SETTLEMENT_LAG_SHORT_PAID', COUNT(*), 0.0 FROM recon_bank_batch
     WHERE batch_status = 'BANK_SHORT_PAY' AND deposit_delay_days > 1
),
causes (effect_type, root_cause, process_owner, recommended_control) AS (
    VALUES
    ('COMMISSION_OVERCHARGE', 'Platform billing engine applies the STANDARD commission tier to PROMO / BUNDLE orders instead of the contracted promotional tier', 'Platform account management / Finance', 'Automated contract-rate audit on every statement line; dispute file per payout cycle'),
    ('PRICE_MARKUP_DRIFT', 'Menu markup not applied on the platform listing, so the settled item value equals the POS base price', 'Menu / Aggregator operations', 'Weekly menu-price sync check between POS and platform menus'),
    ('BANK_SHORT_PAY', 'Bank credit lower than the platform payout batch total', 'Finance / Treasury', 'Batch-level bank match within 2 working days of expected deposit; raise short-pay claim'),
    ('REFUND_ASYMMETRY', 'Platform refunds for missing items or late delivery are not posted back to the POS', 'Store operations / POS integration', 'Refund webhook write-back to POS; daily refund exception report'),
    ('DUPLICATE_POS_ENTRY', 'Webhook retry inserts the same external_order_id twice in the POS', 'POS integration / IT', 'Idempotency key on external_order_id at POS ingestion'),
    ('MISSING_POS_SYNC', 'Orders accepted on the platform tablet during an integration outage never reached the POS', 'POS integration / IT', 'Outage alerting and replay queue; daily platform-to-POS completeness check'),
    ('VAT_BASE_DRIFT', 'Commission calculated on the VAT-exclusive item value although the contract defines a VAT-inclusive base', 'Finance', 'Monitor; document as favourable variance, confirm contract basis in writing'),
    ('TIMING_MIDNIGHT_CUTOFF', 'Platform business day rolls orders placed 23:30-23:59 to the next day while the POS keeps the trading date', 'Finance systems', 'Reconcile on order timestamp rather than business date; timing items auto-cleared'),
    ('SETTLEMENT_LAG', 'Payout credited later than the contracted payout lag', 'Platform finance', 'Track deposit SLA; escalate repeated delays'),
    ('SETTLEMENT_LAG_SHORT_PAID', 'Short-paid batches that were also credited late', 'Platform finance', 'Include in short-pay claim')
)
SELECT c.effect_type,
       COALESCE(n.records, 0) AS records,
       COALESCE(n.value_gbp, 0) AS value_gbp,
       c.root_cause,
       c.process_owner,
       c.recommended_control
FROM causes c
LEFT JOIN counts n ON n.effect_type = c.effect_type
ORDER BY COALESCE(n.value_gbp, 0) DESC;
