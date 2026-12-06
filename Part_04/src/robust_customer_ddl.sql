-- ============================================================
-- CUSTOMER DIMENSION DDL (SQLite)
-- For each object: DROP then CREATE
-- Product / Sales not included
-- ============================================================


-- ============================================================
-- 1.  DDL: Creating the rawCustomer table
-- ============================================================
-- The table represents a "bronze" zone for Customer data.
-- ============================================================
DROP TABLE IF EXISTS rawCustomer;

CREATE TABLE rawCustomer (
    cst_id           INTEGER,
    cst_key          TEXT,
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_create_date  TEXT,
-- ** storing the history  **
    LOAD_TS_UTC      INTEGER,  -- load timestamp (UTC)
    RECORD_SOURCE    TEXT,     -- source
-- ** row hash (technical field) **
    HROW             TEXT      -- concat of all source fields (like HDIFF)
);


-- ============================================================
-- 2. DDL: Creating the refCustomer table
-- ============================================================
-- The table represents refined data 
-- in a "silver" zone for Customer data.
-- ============================================================
DROP TABLE IF EXISTS refCustomer;

CREATE TABLE refCustomer (
    cst_sk           INTEGER,
    cst_code         TEXT,
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
-- ** storing the history  **
    LOAD_TS_UTC      INTEGER,  -- load timestamp (UTC)
    RECORD_SOURCE    TEXT,     -- source
-- ** column difference  **
    HDIFF            TEXT,
-- ** status of the record:
--    'OK' | 'ALL_DATES_INVALID' | 'DUPLICATE_MAX_DATE'
--    | 'INFERRED_BUSINESS_KEY' | 'DUPLICATE_BUSINESS_KEY'
    cst_status       TEXT
);

CREATE UNIQUE INDEX UQ_refCustomer_cst_sk ON refCustomer(cst_sk);

-- ============================================================
-- 3. DDL: Creating the dimCustomer view
-- ============================================================
-- The view displays business data
-- in a "gold" zone for Customer data.
-- ============================================================

DROP VIEW IF EXISTS dimCustomer;

CREATE VIEW dimCustomer AS
SELECT
    cst_sk            AS Customer_Key,
    cst_code          AS "Customer Code",
    cst_firstname     AS "Customer First Name",
    cst_lastname      AS "Customer Last Name",
    cst_updated_date  AS "Customer Last Modified Date"
FROM refCustomer
WHERE cst_status = 'OK';

-- ============================================================
-- 4. INT: intCustomerAmb (ambiguous dates)
-- ============================================================
DROP TABLE IF EXISTS intCustomerAmb;

CREATE TABLE intCustomerAmb (
    cst_sk           INTEGER,
    cst_code         TEXT,
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
    LOAD_TS_UTC      INTEGER,
    RECORD_SOURCE    TEXT,
    src_rowid        INTEGER,  -- representative row (tie-breaker)
    cst_status       TEXT      -- 'ALL_DATES_INVALID' | 'DUPLICATE_MAX_DATE'
);

-- ============================================================
-- 5. INT: intCustomerInf (multiple business keys per surrogate)
-- ============================================================
DROP TABLE IF EXISTS intCustomerInf;

CREATE TABLE intCustomerInf (
    cst_sk           INTEGER,
    cst_code         TEXT,     -- '!INFERRED-<cst_sk>'
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
    LOAD_TS_UTC      INTEGER,
    RECORD_SOURCE    TEXT,
    cst_status       TEXT      -- 'INFERRED_BUSINESS_KEY'
);

-- ============================================================
-- 6. INT: intCustomerDupBk (multiple surrogate keys per business key)
-- ============================================================
DROP TABLE IF EXISTS intCustomerDupBk;

CREATE TABLE intCustomerDupBk (
    cst_sk           INTEGER,
    cst_code         TEXT,     -- real business key
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
    LOAD_TS_UTC      INTEGER,
    RECORD_SOURCE    TEXT,
    cst_status       TEXT      -- 'DUPLICATE_BUSINESS_KEY'
);

-- ============================================================
-- 7. LOG: logCustomer (single journal: Error + Warning)
-- ============================================================
DROP TABLE IF EXISTS logCustomer;

CREATE TABLE logCustomer (
    cst_id           INTEGER,
    cst_key          TEXT,
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_create_date  TEXT,
-- ** storing the history  **
    LOAD_TS_UTC      INTEGER,  -- load timestamp (UTC)
    RECORD_SOURCE    TEXT,     -- source
-- ** status of the record:
--    'SOURCE_DLQ_ROW' | 'SOURCE_DUPLICATE_ROW'
--    | 'ALL_DATES_INVALID' | 'DUPLICATE_MAX_DATE'
--    | 'INFERRED_BUSINESS_KEY' | 'DUPLICATE_BUSINESS_KEY'
    cst_status       TEXT
);

-- ============================================================
-- 8. CLEANUP TRIGGER (scenario 10) — Customer tables only
-- ============================================================
-- USAGE: UPDATE simCurrentLoadScenario SET tls_id = 10;
DROP TRIGGER IF EXISTS clear_raw_ref_when_tls_id_is_10;

CREATE TRIGGER clear_raw_ref_when_tls_id_is_10
AFTER UPDATE OF tls_id ON simCurrentLoadScenario
WHEN NEW.tls_id = 10 AND OLD.tls_id <> 10
BEGIN
  DELETE FROM rawCustomer;
  DELETE FROM refCustomer;

  DELETE FROM intCustomerAmb;
  DELETE FROM intCustomerInf;
  DELETE FROM intCustomerDupBk;
  DELETE FROM logCustomer;
END;
