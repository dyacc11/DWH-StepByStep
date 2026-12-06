-- ============================================================
-- CUSTOMER PIPELINE (SQLite) — ordered by execution
-- CTE zones: rawCustomer -> dedupCustomer -> tfmCustomer -> inf
--            -> rnkCustomer -> stgCustomer
-- refCustomer: (1) STG (UPSERT) -> (2) AMB -> (3) INF -> (4) DupBk
-- logCustomer: duplicates + DLQ + AMB + INF + DupBk
-- ============================================================

-- ============================================================
--  SET CURRENT SCENARIO
-- ============================================================
-- UPDATE simCurrentLoadScenario SET tls_id = 20;   -- change to 1..30 as needed


-- ============================================================
-- 0. Pipeline Task: Process simCustomer to rawCustomer
--
-- Ingestion into a "bronze" zone for Customer data.
-- ============================================================
INSERT INTO rawCustomer
(
    cst_id,
    cst_key,
    cst_firstname,
    cst_lastname,
    cst_create_date,
    LOAD_TS_UTC,
    RECORD_SOURCE,
    HROW
)
SELECT 
    sc.cst_id,
    sc.cst_key,
    sc.cst_firstname,
    sc.cst_lastname,
    sc.cst_create_date,
    cls.tls_id AS LOAD_TS_UTC,
    'CRM' AS RECORD_SOURCE,
    concat_ws('|',sc.cst_id, sc.cst_key, sc.cst_firstname, sc.cst_lastname, sc.cst_create_date, 'CRM') AS HROW
FROM simCustomer AS sc
CROSS JOIN simCurrentLoadScenario AS cls;


-- ============================================================
-- 1. intCustomerDupBk — multiple surrogate keys per business key
--    (all rows; real business key; DUPLICATE_BUSINESS_KEY)
-- ============================================================
DELETE FROM intCustomerDupBk;

WITH dedupCustomer AS (
    SELECT
        rc.cst_id,
        rc.cst_key,
        rc.cst_firstname,
        rc.cst_lastname,
        rc.cst_create_date,
        rc.LOAD_TS_UTC,
        rc.RECORD_SOURCE,
        rc.HROW,
        rc.rowid AS src_rowid,
        ROW_NUMBER() OVER (PARTITION BY rc.HROW ORDER BY rc.rowid ASC) AS rn,
        COUNT(*)      OVER (PARTITION BY rc.HROW) AS same_row_cnt
    FROM rawCustomer AS rc
    INNER JOIN simCurrentLoadScenario AS cls
        ON cls.tls_id = rc.LOAD_TS_UTC
    WHERE
        rc.cst_id  IS NOT NULL
    AND rc.cst_key IS NOT NULL
    AND TRIM(rc.cst_key) <> ''
),
tfmCustomer AS (
    SELECT
        cst_id AS cst_sk,
        TRIM(cst_key) AS cst_code,
        TRIM(COALESCE(cst_firstname,'')) AS cst_firstname,
        TRIM(COALESCE(cst_lastname,''))  AS cst_lastname,
        CASE
            WHEN cst_create_date IS NULL THEN '1900-01-01'
            WHEN date(TRIM(cst_create_date)) IS NULL
              OR date(TRIM(cst_create_date)) <> TRIM(cst_create_date)
                THEN '1900-01-01'
            ELSE date(TRIM(cst_create_date))
        END AS cst_updated_date,
        TRIM(cst_create_date) AS cst_create_date,
        src_rowid,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM dedupCustomer
    WHERE rn = 1
),
dupBk AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        LOAD_TS_UTC,
        RECORD_SOURCE,
        DENSE_RANK() OVER (PARTITION BY cst_code ORDER BY cst_sk ASC) +
        DENSE_RANK() OVER (PARTITION BY cst_code ORDER BY cst_sk DESC) - 1 AS sk_cnt
    FROM tfmCustomer
)
INSERT INTO intCustomerDupBk (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    'DUPLICATE_BUSINESS_KEY' AS cst_status
FROM dupBk
WHERE sk_cnt > 1;

-- ============================================================
-- 2. intCustomerInf — multiple business keys per surrogate key
--    (one representative row; cst_code = '!INFERRED-<cst_sk>')
--    exclude intCustomerDupBk
-- ============================================================
DELETE FROM intCustomerInf;

WITH dedupCustomer AS (
    SELECT
        rc.cst_id,
        rc.cst_key,
        rc.cst_firstname,
        rc.cst_lastname,
        rc.cst_create_date,
        rc.LOAD_TS_UTC,
        rc.RECORD_SOURCE,
        rc.HROW,
        rc.rowid AS src_rowid,
        ROW_NUMBER() OVER (PARTITION BY rc.HROW ORDER BY rc.rowid ASC) AS rn,
        COUNT(*)      OVER (PARTITION BY rc.HROW) AS same_row_cnt
    FROM rawCustomer AS rc
    INNER JOIN simCurrentLoadScenario AS cls
        ON cls.tls_id = rc.LOAD_TS_UTC
    WHERE
        rc.cst_id  IS NOT NULL
    AND rc.cst_key IS NOT NULL
    AND TRIM(rc.cst_key) <> ''
),
tfmCustomer AS (
    SELECT
        cst_id AS cst_sk,
        TRIM(cst_key) AS cst_code,
        TRIM(COALESCE(cst_firstname,'')) AS cst_firstname,
        TRIM(COALESCE(cst_lastname,''))  AS cst_lastname,
        CASE
            WHEN cst_create_date IS NULL THEN '1900-01-01'
            WHEN date(TRIM(cst_create_date)) IS NULL
              OR date(TRIM(cst_create_date)) <> TRIM(cst_create_date)
                THEN '1900-01-01'
            ELSE date(TRIM(cst_create_date))
        END AS cst_updated_date,
        TRIM(cst_create_date) AS cst_create_date,
        src_rowid,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM dedupCustomer
    WHERE rn = 1
),
inf AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        LOAD_TS_UTC,
        RECORD_SOURCE,
        ROW_NUMBER() OVER (
            PARTITION BY cst_sk
            ORDER BY src_rowid DESC          -- tie-breaker: select one row
        ) AS rn,
        DENSE_RANK() OVER (PARTITION BY cst_sk ORDER BY cst_code ASC) +
        DENSE_RANK() OVER (PARTITION BY cst_sk ORDER BY cst_code DESC) - 1 AS key_cnt
    FROM tfmCustomer
    WHERE NOT EXISTS (
        SELECT 1 FROM intCustomerDupBk d WHERE d.cst_sk = tfmCustomer.cst_sk
    )
)
INSERT INTO intCustomerInf (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, cst_status
)
SELECT
    cst_sk,
    CONCAT_WS('-', '!INFERRED', cst_sk) AS cst_code,
    cst_firstname,
    cst_lastname,
    cst_updated_date,
    LOAD_TS_UTC,
    RECORD_SOURCE,
    'INFERRED_BUSINESS_KEY' AS cst_status
FROM inf
WHERE key_cnt > 1
  AND rn = 1;

-- ============================================================
-- 3. intCustomerAmb — ambiguous dates
--    (one representative row; exclude INF and DupBk)
-- ============================================================
DELETE FROM intCustomerAmb;

WITH dedupCustomer AS (
    SELECT
        rc.cst_id,
        rc.cst_key,
        rc.cst_firstname,
        rc.cst_lastname,
        rc.cst_create_date,
        rc.LOAD_TS_UTC,
        rc.RECORD_SOURCE,
        rc.HROW,
        rc.rowid AS src_rowid,
        ROW_NUMBER() OVER (PARTITION BY rc.HROW ORDER BY rc.rowid ASC) AS rn,
        COUNT(*)      OVER (PARTITION BY rc.HROW) AS same_row_cnt
    FROM rawCustomer AS rc
    INNER JOIN simCurrentLoadScenario AS cls
        ON cls.tls_id = rc.LOAD_TS_UTC
    WHERE
        rc.cst_id  IS NOT NULL
    AND rc.cst_key IS NOT NULL
    AND TRIM(rc.cst_key) <> ''
),
tfmCustomer AS (
    SELECT
        cst_id AS cst_sk,
        TRIM(cst_key) AS cst_code,
        TRIM(COALESCE(cst_firstname,'')) AS cst_firstname,
        TRIM(COALESCE(cst_lastname,''))  AS cst_lastname,
        CASE
            WHEN cst_create_date IS NULL THEN '1900-01-01'
            WHEN date(TRIM(cst_create_date)) IS NULL
              OR date(TRIM(cst_create_date)) <> TRIM(cst_create_date)
                THEN '1900-01-01'
            ELSE date(TRIM(cst_create_date))
        END AS cst_updated_date,
        TRIM(cst_create_date) AS cst_create_date,
        src_rowid,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM dedupCustomer
    WHERE rn = 1
),
rnkCustomer AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        ROW_NUMBER() OVER (
            PARTITION BY cst_sk
            ORDER BY cst_updated_date DESC, src_rowid DESC
        ) AS rn,
        COUNT(*) OVER (PARTITION BY cst_sk, cst_updated_date) AS same_dt_cnt,
        MAX(CASE WHEN cst_updated_date <> '1900-01-01' THEN 1 ELSE 0 END)
            OVER (PARTITION BY cst_sk) AS has_real_dt,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM tfmCustomer
    WHERE NOT EXISTS (SELECT 1 FROM intCustomerInf   i WHERE i.cst_sk = tfmCustomer.cst_sk)
      AND NOT EXISTS (SELECT 1 FROM intCustomerDupBk d WHERE d.cst_sk = tfmCustomer.cst_sk)
),
amb AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        LOAD_TS_UTC,
        RECORD_SOURCE,
        rn,
        CASE
            WHEN has_real_dt = 0 THEN 'ALL_DATES_INVALID'
            WHEN cst_updated_date <> '1900-01-01' AND same_dt_cnt > 1
                THEN 'DUPLICATE_MAX_DATE'
            ELSE 'OK'
        END AS cst_status
    FROM rnkCustomer
)
INSERT INTO intCustomerAmb (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, src_rowid, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, NULL, cst_status
FROM amb
WHERE cst_status <> 'OK'
  AND rn = 1;

-- ============================================================
-- 4. refCustomer — (1) STG UPSERT
--    correct rows (exclude AMB, INF, DupBk)
-- ============================================================
WITH dedupCustomer AS (
    SELECT
        rc.cst_id,
        rc.cst_key,
        rc.cst_firstname,
        rc.cst_lastname,
        rc.cst_create_date,
        rc.LOAD_TS_UTC,
        rc.RECORD_SOURCE,
        rc.HROW,
        rc.rowid AS src_rowid,
        ROW_NUMBER() OVER (PARTITION BY rc.HROW ORDER BY rc.rowid ASC) AS rn,
        COUNT(*)      OVER (PARTITION BY rc.HROW) AS same_row_cnt
    FROM rawCustomer AS rc
    INNER JOIN simCurrentLoadScenario AS cls
        ON cls.tls_id = rc.LOAD_TS_UTC
    WHERE
        rc.cst_id  IS NOT NULL
    AND rc.cst_key IS NOT NULL
    AND TRIM(rc.cst_key) <> ''
),
tfmCustomer AS (
    SELECT
        cst_id AS cst_sk,
        TRIM(cst_key) AS cst_code,
        TRIM(COALESCE(cst_firstname,'')) AS cst_firstname,
        TRIM(COALESCE(cst_lastname,''))  AS cst_lastname,
        CASE
            WHEN cst_create_date IS NULL THEN '1900-01-01'
            WHEN date(TRIM(cst_create_date)) IS NULL
              OR date(TRIM(cst_create_date)) <> TRIM(cst_create_date)
                THEN '1900-01-01'
            ELSE date(TRIM(cst_create_date))
        END AS cst_updated_date,
        TRIM(cst_create_date) AS cst_create_date,
        src_rowid,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM dedupCustomer
    WHERE rn = 1
),
rnkCustomer AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        ROW_NUMBER() OVER (
            PARTITION BY cst_sk
            ORDER BY cst_updated_date DESC, src_rowid DESC
        ) AS rn,
        COUNT(*) OVER (PARTITION BY cst_sk, cst_updated_date) AS same_dt_cnt,
        MAX(CASE WHEN cst_updated_date <> '1900-01-01' THEN 1 ELSE 0 END)
            OVER (PARTITION BY cst_sk) AS has_real_dt,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM tfmCustomer
    WHERE NOT EXISTS (SELECT 1 FROM intCustomerInf   i WHERE i.cst_sk = tfmCustomer.cst_sk)
      AND NOT EXISTS (SELECT 1 FROM intCustomerDupBk d WHERE d.cst_sk = tfmCustomer.cst_sk)
),
stgCustomer AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        LOAD_TS_UTC,
        RECORD_SOURCE,
        CONCAT_WS('|', cst_code, cst_firstname, cst_lastname, cst_updated_date, 'OK') AS HDIFF,
        'OK' AS cst_status
    FROM rnkCustomer
    WHERE rn = 1  -- we can use rn instead of date_idx
      AND NOT EXISTS (SELECT 1 FROM intCustomerAmb a WHERE a.cst_sk = rnkCustomer.cst_sk)
)
INSERT INTO refCustomer (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
FROM stgCustomer
WHERE true
ON CONFLICT(cst_sk) DO UPDATE SET
    cst_code         = excluded.cst_code,
    cst_firstname    = excluded.cst_firstname,
    cst_lastname     = excluded.cst_lastname,
    cst_updated_date = excluded.cst_updated_date,
    LOAD_TS_UTC      = excluded.LOAD_TS_UTC,
    RECORD_SOURCE    = excluded.RECORD_SOURCE,
    HDIFF            = excluded.HDIFF,
    cst_status       = excluded.cst_status
WHERE refCustomer.HDIFF IS NOT excluded.HDIFF;

-- ============================================================
-- 5. refCustomer — (2) AMB INSERT (IF NOT EXISTS)
-- ============================================================
INSERT INTO refCustomer (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    CONCAT_WS('|', cst_code, cst_firstname, cst_lastname, cst_updated_date, cst_status) AS HDIFF,
    cst_status
FROM intCustomerAmb
WHERE true
ON CONFLICT(cst_sk) DO NOTHING;

-- ============================================================
-- 6. refCustomer — (3) INF INSERT (IF NOT EXISTS)
-- ============================================================
INSERT INTO refCustomer (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    CONCAT_WS('|', cst_code, cst_firstname, cst_lastname, cst_updated_date, cst_status) AS HDIFF,
    cst_status
FROM intCustomerInf
WHERE true
ON CONFLICT(cst_sk) DO NOTHING;

-- ============================================================
-- 7. refCustomer — (4) DupBk INSERT (IF NOT EXISTS)
-- ============================================================
INSERT INTO refCustomer (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    CONCAT_WS('|', cst_code, cst_firstname, cst_lastname, cst_updated_date, cst_status) AS HDIFF,
    cst_status
FROM intCustomerDupBk
WHERE true
ON CONFLICT(cst_sk) DO NOTHING;

-- ============================================================
-- 8. logCustomer — single journal (Error + Warning)
--    SOURCE_DUPLICATE_ROW + SOURCE_DLQ_ROW + AMB + INF + DupBk
-- ============================================================
WITH dedupCustomer AS (
    SELECT
        rc.cst_id,
        rc.cst_key,
        rc.cst_firstname,
        rc.cst_lastname,
        rc.cst_create_date,
        rc.LOAD_TS_UTC,
        rc.RECORD_SOURCE,
        rc.HROW,
        rc.rowid AS src_rowid,
        ROW_NUMBER() OVER (PARTITION BY rc.HROW ORDER BY rc.rowid ASC) AS rn,
        COUNT(*)      OVER (PARTITION BY rc.HROW) AS same_row_cnt
    FROM rawCustomer AS rc
    INNER JOIN simCurrentLoadScenario AS cls
        ON cls.tls_id = rc.LOAD_TS_UTC
    WHERE
        rc.cst_id  IS NOT NULL
    AND rc.cst_key IS NOT NULL
    AND TRIM(rc.cst_key) <> ''
)
INSERT INTO logCustomer (
    cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date,
    LOAD_TS_UTC, RECORD_SOURCE, cst_status
)
-- (1) duplicate input rows (one representative per duplicate set)
SELECT
    cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    'SOURCE_DUPLICATE_ROW' AS cst_status
FROM dedupCustomer
WHERE rn = 1 AND same_row_cnt > 1

UNION ALL

-- (2) DLQ rows (missing / empty keys)
SELECT
    rc.cst_id, rc.cst_key, rc.cst_firstname, rc.cst_lastname, rc.cst_create_date,
    rc.LOAD_TS_UTC, rc.RECORD_SOURCE,
    'SOURCE_DLQ_ROW' AS cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
    ON cls.tls_id = rc.LOAD_TS_UTC
WHERE
    rc.cst_id IS NULL
 OR rc.cst_key IS NULL
 OR TRIM(rc.cst_key) = ''

UNION ALL

-- (3) AMB rows
SELECT
    rc.cst_id, rc.cst_key, rc.cst_firstname, rc.cst_lastname, rc.cst_create_date,
    rc.LOAD_TS_UTC, rc.RECORD_SOURCE,
    amb.cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
    ON cls.tls_id = rc.LOAD_TS_UTC
INNER JOIN intCustomerAmb AS amb
    ON rc.cst_id = amb.cst_sk

UNION ALL

-- (4) INF rows
SELECT
    rc.cst_id, rc.cst_key, rc.cst_firstname, rc.cst_lastname, rc.cst_create_date,
    rc.LOAD_TS_UTC, rc.RECORD_SOURCE,
    inf.cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
    ON cls.tls_id = rc.LOAD_TS_UTC
INNER JOIN intCustomerInf AS inf
    ON rc.cst_id = inf.cst_sk

UNION ALL

-- (5) DupBk rows
SELECT
    rc.cst_id, rc.cst_key, rc.cst_firstname, rc.cst_lastname, rc.cst_create_date,
    rc.LOAD_TS_UTC, rc.RECORD_SOURCE,
    dup.cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
    ON cls.tls_id = rc.LOAD_TS_UTC
INNER JOIN intCustomerDupBk AS dup
    ON rc.cst_id = dup.cst_sk;

-- ============================================================
-- Pipeline complete
-- ============================================================
