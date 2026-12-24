-- =============================================================================
-- 01_staging_and_dq_checks.sql
-- Multi-Channel POS, Deliveroo & Uber Eats Reconciliation (SYNTHETIC DATA)
--
-- Purpose : Type and standardise the six raw source extracts, quarantine rows that
--           fail critical data-quality rules, and run a formal DQ rule catalogue
--           (completeness, uniqueness, validity/format, range, referential
--           integrity, cross-source consistency) per source system.
-- Dialect : SQLite 3.35+ (CTEs, window functions). Loaded raw tables are all TEXT.
-- Outputs : stg_* tables, dq_quarantine, dq_rule_results, dq_source_scorecard
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Reference data
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS stg_store;
CREATE TABLE stg_store AS
SELECT TRIM(store_id)   AS store_id,
       TRIM(store_name) AS store_name,
       TRIM(city)       AS city,
       TRIM(region)     AS region,
       opened_date
FROM raw_store_master;

DROP TABLE IF EXISTS stg_rate_card;
CREATE TABLE stg_rate_card AS
SELECT UPPER(TRIM(platform))   AS platform,
       TRIM(commission_tier)   AS commission_tier,
       UPPER(TRIM(order_type)) AS order_type,
       CAST(commission_rate AS REAL)   AS commission_rate,
       CAST(menu_markup_rate AS REAL)  AS menu_markup_rate,
       CAST(payout_lag_days AS INTEGER) AS payout_lag_days,
       effective_from,
       effective_to
FROM raw_contract_rate_card;

-- -----------------------------------------------------------------------------
-- 2. POS ledger staging
--    * channel is upper-cased / trimmed ("instore" -> "INSTORE") and mapped to the
--      standard channel domain.
--    * timestamps exported in UK locale (dd/mm/yyyy hh:mm) are repaired from the
--      business_date plus the time portion, and flagged.
--    * amounts are cast to REAL; blank amounts become NULL.
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS stg_pos_all;
CREATE TABLE stg_pos_all AS
WITH typed AS (
    SELECT TRIM(pos_transaction_id)                       AS pos_transaction_id,
           TRIM(store_id)                                 AS store_id,
           UPPER(TRIM(channel))                           AS channel_raw,
           UPPER(TRIM(fulfilment_type))                   AS fulfilment_type,
           NULLIF(TRIM(external_order_id), '')            AS external_order_id,
           TRIM(order_timestamp)                          AS order_timestamp_raw,
           TRIM(business_date)                            AS business_date,
           UPPER(TRIM(order_type))                        AS order_type,
           UPPER(TRIM(order_status))                      AS order_status,
           CASE WHEN TRIM(COALESCE(gross_amount_gbp, '')) = '' THEN NULL
                ELSE CAST(gross_amount_gbp AS REAL) END   AS gross_amount_gbp,
           CAST(COALESCE(NULLIF(TRIM(discount_gbp), ''), '0') AS REAL)      AS discount_gbp,
           CAST(COALESCE(NULLIF(TRIM(refund_amount_gbp), ''), '0') AS REAL) AS refund_amount_gbp,
           CASE WHEN TRIM(COALESCE(net_sales_gbp, '')) = '' THEN NULL
                ELSE CAST(net_sales_gbp AS REAL) END      AS net_sales_gbp,
           UPPER(TRIM(payment_method))                    AS payment_method
    FROM raw_pos_orders
)
SELECT pos_transaction_id,
       store_id,
       channel_raw,
       CASE channel_raw WHEN 'INSTORE' THEN 'IN_STORE' ELSE channel_raw END AS channel,
       fulfilment_type,
       external_order_id,
       order_timestamp_raw,
       CASE
           WHEN order_timestamp_raw GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]'
               THEN order_timestamp_raw
           WHEN order_timestamp_raw GLOB '[0-9][0-9]/[0-9][0-9]/[0-9][0-9][0-9][0-9] [0-9][0-9]:[0-9][0-9]'
               THEN business_date || ' ' || SUBSTR(order_timestamp_raw, 12, 5) || ':00'
           ELSE NULL
       END AS order_timestamp,
       CASE WHEN order_timestamp_raw GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] *' THEN 0 ELSE 1 END
           AS timestamp_repaired_flag,
       business_date,
       order_type,
       order_status,
       gross_amount_gbp,
       discount_gbp,
       refund_amount_gbp,
       net_sales_gbp,
       ROUND(gross_amount_gbp * 0.20 / 1.20, 2) AS vat_amount_gbp,
       payment_method
FROM typed;

-- Quarantine: rows that cannot be used for financial reconciliation.
DROP TABLE IF EXISTS dq_quarantine;
CREATE TABLE dq_quarantine AS
SELECT 'POS' AS source_system, pos_transaction_id AS record_id, store_id,
       CASE WHEN gross_amount_gbp IS NULL THEN 'DQ-POS-01 missing gross amount'
            WHEN order_timestamp IS NULL THEN 'DQ-POS-06 unparseable timestamp'
            WHEN channel NOT IN ('IN_STORE', 'DELIVEROO', 'UBER_EATS') THEN 'DQ-POS-05 invalid channel'
       END AS quarantine_reason
FROM stg_pos_all
WHERE gross_amount_gbp IS NULL
   OR order_timestamp IS NULL
   OR channel NOT IN ('IN_STORE', 'DELIVEROO', 'UBER_EATS');

DROP TABLE IF EXISTS stg_pos;
CREATE TABLE stg_pos AS
SELECT p.*
FROM stg_pos_all p
WHERE NOT EXISTS (SELECT 1 FROM dq_quarantine q WHERE q.source_system = 'POS' AND q.record_id = p.pos_transaction_id);

-- -----------------------------------------------------------------------------
-- 3. Platform statements staging (harmonise Deliveroo and Uber Eats schemas)
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS stg_platform_all;
CREATE TABLE stg_platform_all AS
SELECT 'DELIVEROO'                       AS platform,
       TRIM(settlement_line_id)          AS platform_line_id,
       TRIM(deliveroo_order_id)          AS external_order_id,
       TRIM(restaurant_id)               AS store_id,
       TRIM(order_placed_at)             AS order_placed_at,
       TRIM(business_date)               AS platform_business_date,
       UPPER(TRIM(order_type))           AS order_type,
       CASE WHEN UPPER(TRIM(activity)) = 'CANCELLED' THEN 'CANCELLED' ELSE 'COMPLETED' END AS order_status,
       CAST(gross_item_value_gbp AS REAL) AS item_gross_gbp,
       CAST(commission_rate_billed AS REAL) AS commission_rate_billed,
       CAST(commission_gbp AS REAL)      AS commission_gbp,
       CAST(refund_gbp AS REAL)          AS refund_gbp,
       NULLIF(TRIM(refund_reason), '')   AS refund_reason,
       CAST(net_payout_gbp AS REAL)      AS net_payout_gbp,
       TRIM(payout_batch_id)             AS payout_batch_id
FROM raw_deliveroo_settlements
UNION ALL
SELECT 'UBER_EATS',
       TRIM(payout_line_id),
       TRIM(workflow_id),
       TRIM(store_id),
       TRIM(order_time),
       TRIM(payout_business_date),
       UPPER(TRIM(promotion_flag)),
       CASE WHEN UPPER(TRIM(order_status)) = 'CANCELLED' THEN 'CANCELLED' ELSE 'COMPLETED' END,
       CAST(sales_incl_vat_gbp AS REAL),
       CAST(marketplace_fee_rate AS REAL),
       CAST(marketplace_fee_gbp AS REAL),
       CAST(refunds_gbp AS REAL),
       NULLIF(TRIM(issue_type), ''),
       CAST(payout_gbp AS REAL),
       TRIM(payout_reference)
FROM raw_ubereats_payouts;

-- Exact duplicate statement lines (same platform order exported twice) are removed,
-- keeping the first line id; the removed rows are logged in dq_quarantine.
INSERT INTO dq_quarantine
SELECT platform, platform_line_id, store_id, 'DQ-PLT-02 duplicate statement line'
FROM (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY platform, external_order_id
                                 ORDER BY platform_line_id) AS rn
    FROM stg_platform_all
)
WHERE rn > 1;

DROP TABLE IF EXISTS stg_platform;
CREATE TABLE stg_platform AS
SELECT platform, platform_line_id, external_order_id, store_id, order_placed_at,
       platform_business_date, order_type, order_status, item_gross_gbp,
       commission_rate_billed, commission_gbp, refund_gbp, refund_reason,
       net_payout_gbp, payout_batch_id
FROM (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY platform, external_order_id
                                 ORDER BY platform_line_id) AS rn
    FROM stg_platform_all
)
WHERE rn = 1;

-- -----------------------------------------------------------------------------
-- 4. Bank statement staging
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS stg_bank;
CREATE TABLE stg_bank AS
SELECT TRIM(bank_txn_id)       AS bank_txn_id,
       TRIM(deposit_date)      AS deposit_date,
       TRIM(description)       AS description,
       TRIM(payout_batch_id)   AS payout_batch_id,
       UPPER(TRIM(platform))   AS platform,
       TRIM(store_id)          AS store_id,
       CAST(amount_gbp AS REAL) AS amount_gbp
FROM raw_bank_deposits;

CREATE INDEX IF NOT EXISTS ix_pos_ext ON stg_pos (external_order_id);
CREATE INDEX IF NOT EXISTS ix_plt_ext ON stg_platform (platform, external_order_id);

-- -----------------------------------------------------------------------------
-- 5. DQ rule catalogue results (one row per rule)
--    failed_records / records_checked drive the pass rate; severity drives the
--    weighting in the source scorecard (High = 3, Medium = 2, Low = 1).
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS dq_rule_results;
CREATE TABLE dq_rule_results (
    rule_id          TEXT PRIMARY KEY,
    source_system    TEXT NOT NULL,
    dq_dimension     TEXT NOT NULL,
    severity         TEXT NOT NULL,
    rule_description TEXT NOT NULL,
    records_checked  INTEGER NOT NULL,
    failed_records   INTEGER NOT NULL
);

-- ===== POS =====================================================================
INSERT INTO dq_rule_results
SELECT 'DQ-POS-01', 'POS', 'Completeness', 'High',
       'Gross amount must be populated on every POS transaction',
       COUNT(*), SUM(CASE WHEN gross_amount_gbp IS NULL THEN 1 ELSE 0 END)
FROM stg_pos_all;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-02', 'POS', 'Completeness', 'High',
       'Delivery-channel POS transactions must carry the platform external_order_id',
       COUNT(*), SUM(CASE WHEN external_order_id IS NULL THEN 1 ELSE 0 END)
FROM stg_pos_all WHERE channel IN ('DELIVEROO', 'UBER_EATS');

INSERT INTO dq_rule_results
SELECT 'DQ-POS-03', 'POS', 'Uniqueness', 'High',
       'pos_transaction_id must be unique',
       COUNT(*), COUNT(*) - COUNT(DISTINCT pos_transaction_id)
FROM stg_pos_all;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-04', 'POS', 'Uniqueness', 'High',
       'A platform external_order_id must be rung only once in the POS (duplicate webhook check)',
       COUNT(*), COALESCE(SUM(n - 1), 0)
FROM (SELECT external_order_id, COUNT(*) AS n FROM stg_pos
      WHERE external_order_id IS NOT NULL GROUP BY external_order_id);

INSERT INTO dq_rule_results
SELECT 'DQ-POS-05', 'POS', 'Validity', 'Medium',
       'channel must be one of IN_STORE, DELIVEROO, UBER_EATS (exact code)',
       COUNT(*), SUM(CASE WHEN channel_raw NOT IN ('IN_STORE', 'DELIVEROO', 'UBER_EATS') THEN 1 ELSE 0 END)
FROM stg_pos_all;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-06', 'POS', 'Validity', 'Medium',
       'order_timestamp must use ISO format yyyy-mm-dd hh:mm:ss',
       COUNT(*), SUM(timestamp_repaired_flag)
FROM stg_pos_all;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-07', 'POS', 'Consistency', 'Medium',
       'business_date must equal the calendar date of order_timestamp',
       COUNT(*), SUM(CASE WHEN business_date <> SUBSTR(order_timestamp, 1, 10) THEN 1 ELSE 0 END)
FROM stg_pos_all WHERE order_timestamp IS NOT NULL;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-08', 'POS', 'Accuracy', 'High',
       'net_sales_gbp must equal gross - discount - refund for completed orders, and 0 for cancelled orders',
       COUNT(*), SUM(CASE
            WHEN order_status = 'CANCELLED' AND ABS(net_sales_gbp) > 0.005 THEN 1
            WHEN order_status <> 'CANCELLED'
                 AND ABS(net_sales_gbp - (gross_amount_gbp - discount_gbp - refund_amount_gbp)) > 0.011 THEN 1
            ELSE 0 END)
FROM stg_pos_all WHERE gross_amount_gbp IS NOT NULL;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-09', 'POS', 'Range', 'High',
       'Amounts must be non-negative and refund must not exceed gross',
       COUNT(*), SUM(CASE WHEN gross_amount_gbp < 0 OR refund_amount_gbp < 0
                            OR refund_amount_gbp - gross_amount_gbp > 0.011 THEN 1 ELSE 0 END)
FROM stg_pos_all WHERE gross_amount_gbp IS NOT NULL;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-10', 'POS', 'Referential integrity', 'High',
       'store_id must exist in store_master',
       COUNT(*), SUM(CASE WHEN s.store_id IS NULL THEN 1 ELSE 0 END)
FROM stg_pos_all p LEFT JOIN stg_store s ON s.store_id = p.store_id;

INSERT INTO dq_rule_results
SELECT 'DQ-POS-11', 'POS', 'Range', 'Medium',
       'business_date must fall within the reporting period 2026-01-01 to 2026-06-30',
       COUNT(*), SUM(CASE WHEN business_date < '2026-01-01' OR business_date > '2026-06-30' THEN 1 ELSE 0 END)
FROM stg_pos_all;

-- ===== Platforms ===============================================================
INSERT INTO dq_rule_results
SELECT 'DQ-PLT-01', 'PLATFORM', 'Completeness', 'High',
       'Platform order id, store, item value and net payout must be populated',
       COUNT(*), SUM(CASE WHEN external_order_id IS NULL OR external_order_id = '' OR store_id IS NULL
                            OR item_gross_gbp IS NULL OR net_payout_gbp IS NULL THEN 1 ELSE 0 END)
FROM stg_platform_all;

INSERT INTO dq_rule_results
SELECT 'DQ-PLT-02', 'PLATFORM', 'Uniqueness', 'High',
       'Each platform order must appear once across the settlement statements',
       COUNT(*), COUNT(*) - COUNT(DISTINCT platform || '|' || external_order_id)
FROM stg_platform_all;

INSERT INTO dq_rule_results
SELECT 'DQ-PLT-03', 'PLATFORM', 'Accuracy', 'High',
       'net_payout must equal item gross - commission - refunds (cancelled orders = 0)',
       COUNT(*), SUM(CASE
            WHEN order_status = 'CANCELLED' AND ABS(net_payout_gbp) > 0.005 THEN 1
            WHEN order_status <> 'CANCELLED'
                 AND ABS(net_payout_gbp - (item_gross_gbp - commission_gbp - refund_gbp)) > 0.011 THEN 1
            ELSE 0 END)
FROM stg_platform;

INSERT INTO dq_rule_results
SELECT 'DQ-PLT-04', 'PLATFORM', 'Referential integrity', 'High',
       'store_id on platform statements must exist in store_master',
       COUNT(*), SUM(CASE WHEN s.store_id IS NULL THEN 1 ELSE 0 END)
FROM stg_platform p LEFT JOIN stg_store s ON s.store_id = p.store_id;

INSERT INTO dq_rule_results
SELECT 'DQ-PLT-05', 'PLATFORM', 'Referential integrity', 'Medium',
       'platform + order_type must map to a contracted commission tier on the rate card',
       COUNT(*), SUM(CASE WHEN r.platform IS NULL THEN 1 ELSE 0 END)
FROM stg_platform p
LEFT JOIN stg_rate_card r ON r.platform = p.platform AND r.order_type = p.order_type;

INSERT INTO dq_rule_results
SELECT 'DQ-PLT-06', 'PLATFORM', 'Validity', 'Medium',
       'commission_rate_billed must be between 0 and 0.50',
       COUNT(*), SUM(CASE WHEN commission_rate_billed < 0 OR commission_rate_billed > 0.50 THEN 1 ELSE 0 END)
FROM stg_platform;

INSERT INTO dq_rule_results
SELECT 'DQ-PLT-07', 'PLATFORM', 'Consistency', 'Low',
       'platform business date must be the order date or the following day (midnight cutoff)',
       COUNT(*), SUM(CASE WHEN JULIANDAY(platform_business_date) - JULIANDAY(SUBSTR(order_placed_at, 1, 10))
                               NOT IN (0, 1) THEN 1 ELSE 0 END)
FROM stg_platform;

-- ===== Bank ====================================================================
INSERT INTO dq_rule_results
SELECT 'DQ-BNK-01', 'BANK', 'Completeness', 'High',
       'Bank credits must carry a payout_batch_id, date and amount',
       COUNT(*), SUM(CASE WHEN payout_batch_id IS NULL OR payout_batch_id = '' OR deposit_date IS NULL
                            OR amount_gbp IS NULL THEN 1 ELSE 0 END)
FROM stg_bank;

INSERT INTO dq_rule_results
SELECT 'DQ-BNK-02', 'BANK', 'Uniqueness', 'High',
       'bank_txn_id must be unique',
       COUNT(*), COUNT(*) - COUNT(DISTINCT bank_txn_id)
FROM stg_bank;

INSERT INTO dq_rule_results
SELECT 'DQ-BNK-03', 'BANK', 'Referential integrity', 'High',
       'payout_batch_id on bank credits must exist on a platform statement',
       COUNT(*), SUM(CASE WHEN b.payout_batch_id IS NULL THEN 1 ELSE 0 END)
FROM stg_bank k LEFT JOIN (SELECT DISTINCT payout_batch_id FROM stg_platform) b
  ON b.payout_batch_id = k.payout_batch_id;

INSERT INTO dq_rule_results
SELECT 'DQ-BNK-04', 'BANK', 'Range', 'High',
       'Bank credit amounts must be positive',
       COUNT(*), SUM(CASE WHEN amount_gbp <= 0 THEN 1 ELSE 0 END)
FROM stg_bank;

INSERT INTO dq_rule_results
SELECT 'DQ-BNK-05', 'BANK', 'Validity', 'Medium',
       'deposit_date must be ISO yyyy-mm-dd',
       COUNT(*), SUM(CASE WHEN deposit_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' THEN 0 ELSE 1 END)
FROM stg_bank;

-- ===== Cross-source ============================================================
INSERT INTO dq_rule_results
SELECT 'DQ-XSR-01', 'CROSS_SOURCE', 'Consistency', 'Medium',
       'Platform order_type must agree with the POS order_type for matched orders',
       COUNT(*), SUM(CASE WHEN p.order_type <> l.order_type THEN 1 ELSE 0 END)
FROM stg_platform l
JOIN stg_pos p ON p.external_order_id = l.external_order_id;

INSERT INTO dq_rule_results
SELECT 'DQ-XSR-02', 'CROSS_SOURCE', 'Completeness', 'High',
       'Every completed platform order must have a POS record (integration completeness)',
       COUNT(*), SUM(CASE WHEN p.external_order_id IS NULL THEN 1 ELSE 0 END)
FROM stg_platform l
LEFT JOIN (SELECT DISTINCT external_order_id FROM stg_pos WHERE external_order_id IS NOT NULL) p
  ON p.external_order_id = l.external_order_id;

-- -----------------------------------------------------------------------------
-- 6. DQ scorecard per source: severity-weighted pass rate
-- -----------------------------------------------------------------------------
DROP TABLE IF EXISTS dq_rule_results_scored;
CREATE TABLE dq_rule_results_scored AS
SELECT rule_id, source_system, dq_dimension, severity, rule_description,
       records_checked, failed_records,
       ROUND(100.0 * (records_checked - failed_records) / NULLIF(records_checked, 0), 2) AS pass_rate_pct,
       CASE WHEN failed_records = 0 THEN 'PASS' ELSE 'FAIL' END AS rule_status,
       CASE severity WHEN 'High' THEN 3 WHEN 'Medium' THEN 2 ELSE 1 END AS severity_weight
FROM dq_rule_results;

DROP TABLE IF EXISTS dq_source_scorecard;
CREATE TABLE dq_source_scorecard AS
SELECT source_system,
       COUNT(*)                                   AS rules_executed,
       SUM(CASE WHEN rule_status = 'FAIL' THEN 1 ELSE 0 END) AS rules_failed,
       SUM(failed_records)                        AS failed_records,
       ROUND(SUM(severity_weight * pass_rate_pct) / SUM(severity_weight), 2) AS weighted_dq_score
FROM dq_rule_results_scored
GROUP BY source_system;
